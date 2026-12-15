import Darwin
import Foundation

private nonisolated final class TestFileManager: FileManager, @unchecked Sendable {
    private let testTrash: URL?
    private let failReplacement: Bool

    init(testTrash: URL? = nil, failReplacement: Bool = false) {
        self.testTrash = testTrash
        self.failReplacement = failReplacement
        super.init()
    }

    override func url(
        for directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask,
        appropriateFor url: URL?, create shouldCreate: Bool
    ) throws -> URL {
        // Require an existing reference even on systems that don't create it as a side effect.
        if directory == .itemReplacementDirectory, url.map({ fileExists(atPath: $0.path) }) != true {
            throw CocoaError(.fileNoSuchFile)
        }
        return try super.url(for: directory, in: domain, appropriateFor: url, create: shouldCreate)
    }

    override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        // Never touch the real Trash. Initial installs must not replace a placeholder.
        guard let testTrash else { throw CocoaError(.fileWriteFileExists) }
        let target = testTrash.appendingPathComponent(url.lastPathComponent)
        try moveItem(at: url, to: target)
        resultingItemURL?.pointee = target as NSURL
    }

    override func replaceItem(
        at original: URL, withItemAt replacement: URL, backupItemName: String?,
        options: ItemReplacementOptions, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?
    ) throws {
        if failReplacement, let backupItemName {
            let backup = original.deletingLastPathComponent().appendingPathComponent(backupItemName)
            try moveItem(at: original, to: backup)
            throw CocoaError(.fileWriteUnknown, userInfo: ["NSFileOriginalItemLocationKey": backup])
        }
        try super.replaceItem(
            at: original, withItemAt: replacement, backupItemName: backupItemName,
            options: options, resultingItemURL: resultingItemURL
        )
    }
}

@main
struct InstallServiceTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let files = TestFileManager()

    static func main() async throws {
        let root = files.temporaryDirectory.appendingPathComponent("PoppyTests-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        try await testStaging(in: root)
        try await testCancellableCopy(in: root)
        try await testMidCopyCancellation(in: root)
        try await testInvalidBundles(in: root)
        try await testZip(in: root)
        try await testOverlappingFolders(in: root)
        try await testReplacement(in: root)
    }

    private static func testStaging(in root: URL) async throws {
        let destination = root.appendingPathComponent("Install", isDirectory: true)
        let notes = destination.appendingPathComponent(".poppy-staging-notes")
        let otherInstall = destination.appendingPathComponent(".poppy-staging-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: otherInstall, withIntermediateDirectories: true)
        let sentinel = otherInstall.appendingPathComponent("in-progress")
        let data = Data("keep me".utf8)
        try data.write(to: notes)
        try data.write(to: sentinel)

        let source = try makeApp(named: "Sample", in: root)
        let result = try await InstallService(fileManager: files).install(
            sourceURL: source,
            kind: .appBundle,
            installDirectory: destination,
            deleteAfterInstall: false
        ) { _ in }

        try expect(files.fileExists(atPath: source.path), "The source should be kept")
        try expect(files.fileExists(atPath: result.appURL.path), "The staged app should be installed")
        try expect(try Data(contentsOf: notes) == data, "Unrelated hidden file was changed")
        try expect(try Data(contentsOf: sentinel) == data, "A different install's staging folder was changed")
        let contents = try files.contentsOfDirectory(atPath: destination.path)
        try expect(contents.count == 3, "Unexpected files left in the install folder")
    }

    private static func testCancellableCopy(in root: URL) async throws {
        let source = try makeApp(named: "Copy", in: root)
        let resources = source.appendingPathComponent("Contents/Resources", isDirectory: true)
        try files.createDirectory(at: resources, withIntermediateDirectories: false)
        let link = resources.appendingPathComponent("Link")
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "../MacOS/Copy")
        let attribute = "test.poppy.fixture"
        let metadata = Data("metadata".utf8)
        let written = metadata.withUnsafeBytes { setxattr(source.path, attribute, $0.baseAddress, $0.count, 0, 0) }
        try expect(written == 0, "Could not prepare fixture metadata")

        let interrupted = root.appendingPathComponent("Interrupted.app")
        do {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try InstallService.copyBundle(at: source, to: interrupted)
            }.value
            throw Failure(description: "Expected an interrupted copy")
        } catch is CancellationError {
            let executable = interrupted.appendingPathComponent("Contents/MacOS/Copy")
            try expect(!files.fileExists(atPath: executable.path), "Continued copying after cancellation")
        }

        let complete = root.appendingPathComponent("Complete.app")
        try InstallService.copyBundle(at: source, to: complete)
        var copied = Data(count: metadata.count)
        let count = copied.withUnsafeMutableBytes { getxattr(complete.path, attribute, $0.baseAddress, $0.count, 0, 0) }
        try expect(count == metadata.count && copied == metadata, "Lost extended attributes")
        let copiedLink = complete.appendingPathComponent("Contents/Resources/Link")
        try expect(try files.destinationOfSymbolicLink(atPath: copiedLink.path) == "../MacOS/Copy", "Followed a link")
        try expect(files.isExecutableFile(atPath: copiedLink.path), "Lost executable permissions")

        // An unsupported entry must fail the copy, never commit a partial app.
        let pipe = resources.appendingPathComponent("Pipe")
        try expect(mkfifo(pipe.path, 0o600) == 0, "Could not create test FIFO")
        let directory = root.appendingPathComponent("FailedCopy", isDirectory: true)
        do {
            _ = try await InstallService(fileManager: files).install(
                sourceURL: source, kind: .appBundle, installDirectory: directory, deleteAfterInstall: true
            ) { _ in }
            throw Failure(description: "Committed an incomplete copy")
        } catch InstallServiceError.copyFailed {
            try expect(try files.contentsOfDirectory(atPath: directory.path).isEmpty, "Left a partial app")
            try expect(files.fileExists(atPath: source.path), "Lost the original download")
        }
    }

    private static func testMidCopyCancellation(in root: URL) async throws {
        let source = root.appendingPathComponent("SeveralFiles.app", isDirectory: true)
        let destination = root.appendingPathComponent("PartialCopy.app", isDirectory: true)
        try files.createDirectory(at: source, withIntermediateDirectories: false)
        let names = ["one", "two", "three", "four"]
        for name in names {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }

        // Cancel after the first completed file, regardless of directory order,
        // storage speed or whether the volume supports APFS clones.
        do {
            try await Task.detached {
                try InstallService.copyBundle(at: source, to: destination) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }.value
            throw Failure(description: "Expected cancellation during a running copy")
        } catch is CancellationError {
            let copied = try files.contentsOfDirectory(atPath: destination.path)
            try expect(copied.count == 1, "Expected exactly one completed file, found \(copied.count)")
            let bytes = try Data(contentsOf: destination.appendingPathComponent(copied[0]))
            try expect(bytes == Data(copied[0].utf8), "The first copied file was incomplete")
            try expect(try files.contentsOfDirectory(atPath: source.path).sorted() == names.sorted(), "Source changed")
        }
    }

    private static func testInvalidBundles(in root: URL) async throws {
        let plain = root.appendingPathComponent("Plain.app")
        try Data("not an app".utf8).write(to: plain)
        let empty = root.appendingPathComponent("Empty.app", isDirectory: true)
        try files.createDirectory(at: empty, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("Shortcut.app")
        try files.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("Sample.app"))
        let partial = try makeApp(named: "Partial", in: root)
        try files.removeItem(at: partial.appendingPathComponent("Contents/MacOS/Partial"))
        let truncated = try makeApp(named: "Truncated", in: root)
        let emptyExecutable = truncated.appendingPathComponent("Contents/MacOS/Truncated")
        try Data().write(to: emptyExecutable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: emptyExecutable.path)

        // The source works but its absolute link still points back to the download after copying.
        let linked = try makeApp(named: "Linked", in: root)
        let executable = linked.appendingPathComponent("Contents/MacOS/Linked")
        let target = linked.appendingPathComponent("Contents/MacOS/Target")
        try files.moveItem(at: executable, to: target)
        try files.createSymbolicLink(at: executable, withDestinationURL: target)

        let destination = root.appendingPathComponent("Protected", isDirectory: true)
        for source in [plain, empty, link, partial, truncated, linked] {
            let name = source.deletingPathExtension().lastPathComponent
            let existing = try makeApp(named: name, in: destination)
            let marker = existing.appendingPathComponent("original")
            try Data().write(to: marker)
            do {
                _ = try await InstallService(fileManager: files).install(
                    sourceURL: source,
                    kind: .appBundle,
                    installDirectory: destination,
                    deleteAfterInstall: false
                ) { _ in }
                throw Failure(description: "Accepted invalid app \(name)")
            } catch InstallServiceError.noAppFound where source != linked {
                // Invalid before the copy.
            } catch InstallServiceError.copyFailed(let reason) where source == linked {
                try expect(reason.contains("copied app bundle"), "Missing staged-copy failure explanation")
            }
            try expect(files.fileExists(atPath: marker.path), "Existing app changed for \(name)")
        }

        // Recheck the same path after a partial download completes.
        _ = try makeApp(named: "Empty", in: root)
        try expect(AppBundleMetadata.executableURL(in: empty) != nil, "Completed download still looks incomplete")
        // Leave an executable at the fallback path too. Only missing metadata should reject the bundle.
        try files.copyItem(
            at: empty.appendingPathComponent("Contents/MacOS/Empty"),
            to: empty.appendingPathComponent("Empty")
        )
        try files.removeItem(at: empty.appendingPathComponent("Contents/Info.plist"))
        try expect(AppBundleMetadata.executableURL(in: empty) == nil, "Stale metadata accepted after removal")
    }

    private static func testZip(in root: URL) async throws {
        let source = try makeApp(named: "Zipped", in: root)
        let zip = root.appendingPathComponent("Archive.zip")
        let archive = try await Shell.run("/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", source.path, zip.path])
        try expect(archive.status == 0, "Could not create the ZIP fixture")
        let result = try await InstallService(fileManager: files).install(
            sourceURL: zip,
            kind: .zipArchive,
            installDirectory: root.appendingPathComponent("Extracted", isDirectory: true),
            deleteAfterInstall: false
        ) { _ in }
        try expect(result.appURL.lastPathComponent == "Zipped.app", "Expected a valid extracted app")
        try expect(files.fileExists(atPath: zip.path), "Expected the original ZIP to be kept")
    }

    private static func testOverlappingFolders(in root: URL) async throws {
        let source = try makeApp(named: "Overlap", in: root)
        let alias = root.appendingPathComponent("Alias", isDirectory: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: root)
        let service = InstallService(fileManager: files)
        for folder in [root, alias] {
            let result = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: true
            ) { _ in }
            try expect(result.appURL == source && result.warnings.isEmpty, "Installing in place must leave the app alone")
        }

        let inside = alias.appendingPathComponent("Overlap.app/Contents/New/Folder", isDirectory: true)
        let nested = try makeApp(named: "Overlap", in: source)
        for (input, destination) in [(source, source), (source, inside), (nested, root)] {
            do {
                _ = try await service.install(
                    sourceURL: input, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
                ) { _ in }
                throw Failure(description: "Allowed overlapping source and destination")
            } catch InstallServiceError.copyFailed {
                try expect(files.fileExists(atPath: input.path), "Lost the original download")
            }
        }
        try expect(!files.fileExists(atPath: inside.path), "Created a folder inside the original download")
    }

    private static func testReplacement(in root: URL) async throws {
        let folder = root.appendingPathComponent("Updates", isDirectory: true)
        let source = try makeApp(named: "Update", in: root)
        let existing = try makeApp(named: "Update", in: folder)
        let marker = existing.appendingPathComponent("old-version")
        try Data().write(to: marker)
        let alias = root.appendingPathComponent("Running.app")
        try files.createSymbolicLink(at: alias, withDestinationURL: existing)
        let trash = root.appendingPathComponent("TestTrash", isDirectory: true)
        try files.createDirectory(at: trash, withIntermediateDirectories: false)

        func install(using manager: TestFileManager, running: [URL] = []) async throws -> InstallResult {
            let service = InstallService(fileManager: manager, runningAppURLs: { running })
            return try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: false
            ) { _ in }
        }

        do {
            _ = try await install(using: files, running: [alias])
            throw Failure(description: "Replaced a running app through a different path")
        } catch InstallServiceError.appRunning {
            try expect(files.fileExists(atPath: marker.path), "Running app changed")
        }
        do {
            _ = try await install(using: TestFileManager(failReplacement: true))
            throw Failure(description: "Expected injected replacement failure")
        } catch InstallServiceError.replaceFailed {
            try expect(files.fileExists(atPath: marker.path), "Failure did not restore the original")
        }

        let result = try await install(using: TestFileManager(testTrash: trash))
        try expect(result.warnings.isEmpty, "Unexpected warning after a successful replacement")
        try expect(!files.fileExists(atPath: marker.path), "Old app is still installed")
        let removed = try files.subpathsOfDirectory(atPath: trash.path)
        try expect(removed.contains { $0.hasSuffix("/old-version") }, "Previous version was not retained in test Trash")

        try Data().write(to: marker)
        let warning = try await install(using: files)
        let retained = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { files.fileExists(atPath: $0.appendingPathComponent("old-version").path) }
        guard let retained else { throw Failure(description: "Lost the original when Trash failed") }
        let recoveryPath = folder.appendingPathComponent(retained.lastPathComponent).path
        try expect(warning.warnings.first?.contains(recoveryPath) == true, "Missing backup recovery path")

        try files.removeItem(at: existing)
        try Data("keep".utf8).write(to: folder.appendingPathComponent("Update.app"))
        do {
            _ = try await install(using: files)
            throw Failure(description: "Replaced a non-application destination")
        } catch InstallServiceError.replaceFailed {
            let saved = try Data(contentsOf: folder.appendingPathComponent("Update.app"))
            try expect(saved == Data("keep".utf8), "Overwrote unrelated data")
        }
    }

    // An inert bundle with realistic metadata. Tests never launch it.
    private static func makeApp(named name: String, in parent: URL) throws -> URL {
        let app = parent.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let bin = contents.appendingPathComponent("MacOS", isDirectory: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": name, "CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.poppy.\(name)"]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        let executable = bin.appendingPathComponent(name)
        try Data("fixture".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
}

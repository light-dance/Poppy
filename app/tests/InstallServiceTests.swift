import Darwin
import Foundation
import Synchronization

private nonisolated final class TestFileManager: FileManager, @unchecked Sendable {
    static let stagingDirectories = Mutex<[URL]>([])
    private let testTrash: URL?
    private let failReplacement: Bool
    private let removeAfterReplacement: URL?

    init(testTrash: URL? = nil, failReplacement: Bool = false, removeAfterReplacement: URL? = nil) {
        self.testTrash = testTrash
        self.failReplacement = failReplacement
        self.removeAfterReplacement = removeAfterReplacement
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
        let allocated = try super.url(for: directory, in: domain, appropriateFor: url, create: shouldCreate)
        if directory == .itemReplacementDirectory {
            Self.stagingDirectories.withLock { $0.append(allocated) }
        }
        return allocated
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
        if original == removeAfterReplacement { try removeItem(at: original) }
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
        try await testZipCandidates(in: root)
        try await testOverlappingFolders(in: root)
        try await testReplacement(in: root)
        try await testSourceIdentity(in: root)
        try await testSourceCleanup(in: root)
        try await testInstalledCopyBeforeCleanup(in: root)
        try await testDeferredBackupCleanup(in: root)
        try await testDestinationIdentity(in: root)
        try await testNestedChanges(in: root)
        let leftovers = TestFileManager.stagingDirectories.withLock { $0 }.filter { files.fileExists(atPath: $0.path) }
        try expect(leftovers.isEmpty, "Staging folders were left behind at \(leftovers.map(\.path))")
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
        try expect(result.sourceCleanup == .kept, "Disabled cleanup was not reported as kept")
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
                try InstallService.copyItem(at: source, to: interrupted, recursive: true)
            }.value
            throw Failure(description: "Expected an interrupted copy")
        } catch is CancellationError {
            let executable = interrupted.appendingPathComponent("Contents/MacOS/Copy")
            try expect(!files.fileExists(atPath: executable.path), "Continued copying after cancellation")
        }

        let complete = root.appendingPathComponent("Complete.app")
        try InstallService.copyItem(at: source, to: complete, recursive: true)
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
                try InstallService.copyItem(at: source, to: destination, recursive: true) {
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

        let trash = root.appendingPathComponent("ZIPTrash", isDirectory: true)
        try files.createDirectory(at: trash, withIntermediateDirectories: false)
        let replacement = Data("new download".utf8)
        let changed = try await InstallService(fileManager: TestFileManager(testTrash: trash)).install(
            sourceURL: zip,
            kind: .zipArchive,
            installDirectory: root.appendingPathComponent("ChangedZIP", isDirectory: true),
            deleteAfterInstall: true
        ) { step in
            if step == "Cleaning up download" { try? replacement.write(to: zip) }
        }
        try expect(changed.sourceCleanup == .failed, "In-place ZIP changes should prevent cleanup")
        try expect(try Data(contentsOf: zip) == replacement, "Lost the updated ZIP")
    }

    private static func testZipCandidates(in root: URL) async throws {
        let contents = root.appendingPathComponent("Candidates", isDirectory: true)
        let destination = root.appendingPathComponent("CandidatesInstalled", isDirectory: true)
        let placeholder = try makeApp(named: "APlaceholder", in: contents)
        try files.removeItem(at: placeholder.appendingPathComponent("Contents/MacOS/APlaceholder"))
        _ = try makeApp(named: "Helper", in: placeholder.appendingPathComponent("Contents/Helpers"))
        _ = try makeApp(named: "Uninstall", in: contents)

        func installArchive(_ name: String) async throws -> InstallResult {
            let zip = root.appendingPathComponent(name)
            let archive = try await Shell.run("/usr/bin/ditto", arguments: ["-c", "-k", contents.path, zip.path])
            try expect(archive.status == 0, "Could not create the multi-app ZIP")
            return try await InstallService(fileManager: files).install(
                sourceURL: zip, kind: .zipArchive, installDirectory: destination, deleteAfterInstall: false
            ) { _ in }
        }

        do {
            _ = try await installArchive("Incomplete.zip")
            throw Failure(description: "An invalid main app caused a helper or uninstaller to be installed")
        } catch InstallServiceError.noAppFound {}

        _ = try makeApp(named: "Valid", in: contents.appendingPathComponent("Apps"))
        _ = try makeApp(named: "Another", in: contents.appendingPathComponent("Apps/Extras"))
        let result = try await installArchive("Multiple.zip")
        try expect(result.appURL.lastPathComponent == "Valid.app", "Expected the shallowest valid application")
        try expect(result.bundleIdentifier == "test.poppy.Valid", "Recorded the placeholder's identifier")
        try expect(try files.contentsOfDirectory(atPath: destination.path) == ["Valid.app"], "Installed an extra app")
        try expect(files.fileExists(atPath: root.appendingPathComponent("Multiple.zip").path), "Lost the archive")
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

    private static func testSourceIdentity(in root: URL) async throws {
        let source = try makeApp(named: "Queued", in: root)
        guard let expected = InstallerFileSnapshot.read(at: source)?.identity else {
            throw Failure(description: "Missing source identity")
        }
        try files.moveItem(at: source, to: root.appendingPathComponent("First.app"))
        _ = try makeApp(named: "Queued", in: root)
        let destination = root.appendingPathComponent("StaleApproval", isDirectory: true)
        let service = InstallService(fileManager: files)
        do {
            _ = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true,
                expectedSourceIdentity: expected
            ) { _ in }
            throw Failure(description: "Installed a replacement using a stale approval")
        } catch InstallServiceError.missingFile {
            try expect(!files.fileExists(atPath: destination.path), "Stale approval created an install folder")
        }
        do {
            _ = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
            ) { step in
                if step.hasPrefix("Copying") {
                    try? files.moveItem(at: source, to: root.appendingPathComponent("Second.app"))
                    _ = try? makeApp(named: "Queued", in: root)
                }
            }
            throw Failure(description: "Installed a download replaced during the progress callback")
        } catch InstallServiceError.missingFile {
            try expect(try files.contentsOfDirectory(atPath: destination.path).isEmpty, "Unexpected committed app")
        }
    }

    private static func testSourceCleanup(in root: URL) async throws {
        let trash = root.appendingPathComponent("SourceTrash", isDirectory: true)
        let destination = root.appendingPathComponent("Cleanup", isDirectory: true)
        try files.createDirectory(at: trash, withIntermediateDirectories: false)
        let service = InstallService(fileManager: TestFileManager(testTrash: trash))
        let source = try makeApp(named: "Disposable", in: root)
        let success = try await service.install(
            sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
        ) { _ in }
        try expect(success.sourceCleanup == .trashed && success.warnings.isEmpty, "Cleanup did not succeed")
        try expect(files.fileExists(atPath: trash.appendingPathComponent("Disposable.app").path), "Trash is empty")

        let cancelledSource = try makeApp(named: "Cancelled", in: root)
        let task = Task {
            try await service.install(
                sourceURL: cancelledSource, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
            ) { step in
                if step == "Cleaning up download" { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let cancelled = try await task.value
        try expect(task.isCancelled, "The cleanup cancellation callback did not run")
        try expect(cancelled.sourceCleanup == .kept, "Cancellation after placement should keep the download")
        try expect(files.fileExists(atPath: cancelledSource.path), "Removed the download after cancellation")
        try expect(files.fileExists(atPath: cancelled.appURL.path), "Lost the committed app after cancellation")

        let protected = try makeApp(named: "Protected", in: root)
        let failure = try await InstallService(fileManager: files).install(
            sourceURL: protected, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
        ) { _ in }
        try expect(failure.sourceCleanup == .failed && !failure.warnings.isEmpty, "Missing cleanup failure")
        try expect(files.fileExists(atPath: protected.path), "Lost the protected download")

        let reused = try makeApp(named: "Reused", in: root)
        let concurrent = try makeApp(named: "Next", in: root)
        let replaced = try await service.install(
            sourceURL: reused, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
        ) { step in
            if step == "Cleaning up download" {
                try? files.moveItem(at: reused, to: root.appendingPathComponent("Moved.app"))
                try? files.moveItem(at: concurrent, to: reused)
            }
        }
        try expect(replaced.sourceCleanup == .failed, "Reported that a replacement was cleaned up")
        try expect(files.fileExists(atPath: reused.appendingPathComponent("Contents/MacOS/Next").path), "Lost the new download")
        try expect(files.fileExists(atPath: replaced.appURL.path), "Lost the completed install")

        let edited = try makeApp(named: "Edited", in: root)
        let executable = edited.appendingPathComponent("Contents/MacOS/Edited")
        let newData = Data("changed after copying".utf8)
        let changed = try await service.install(
            sourceURL: edited, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
        ) { step in
            if step == "Cleaning up download" { try? newData.write(to: executable) }
        }
        try expect(changed.sourceCleanup == .failed, "Missed a changed executable inside an unchanged folder")
        try expect(try Data(contentsOf: executable) == newData, "Lost the changed executable")
    }

    private static func testInstalledCopyBeforeCleanup(in root: URL) async throws {
        let trash = root.appendingPathComponent("InstallCheckTrash", isDirectory: true)
        let destination = root.appendingPathComponent("InstallCheck", isDirectory: true)
        try files.createDirectory(at: trash, withIntermediateDirectories: false)
        let service = InstallService(fileManager: TestFileManager(testTrash: trash), runningAppURLs: { [] })

        // A second valid bundle at the same path is not the copy Poppy committed.
        let other = try makeApp(named: "ChangedCopy", in: root.appendingPathComponent("Other"))
        for name in ["MissingCopy", "ChangedCopy", "EditedCopy"] {
            let source = try makeApp(named: name, in: root)
            let installed = destination.appendingPathComponent(source.lastPathComponent)
            let executable = installed.appendingPathComponent("Contents/MacOS/\(name)")
            let result = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
            ) { step in
                guard step == "Cleaning up download" else { return }
                if name == "EditedCopy" {
                    try? Data("updated".utf8).write(to: executable)
                } else {
                    try? files.removeItem(at: installed)
                    if name == "ChangedCopy" { try? files.moveItem(at: other, to: installed) }
                }
            }
            try expect(result.sourceCleanup == .failed, "Discarded the installer after \(name)")
            try expect(result.sourceKey == nil, "Authorized later cleanup after \(name)")
            try expect(result.warnings.contains { $0.contains(installed.path) }, "Missing installed-copy warning")
            try expect(files.fileExists(atPath: source.path), "Lost the only copy of \(name)")
        }
        try expect(!files.fileExists(atPath: other.path), "Replacement fixture did not run")
        try expect(try files.contentsOfDirectory(atPath: trash.path).isEmpty, "Unexpected cleanup")

        let interrupted = try makeApp(named: "MissingUpdate", in: root)
        let previous = try makeApp(named: "MissingUpdate", in: destination)
        try Data().write(to: previous.appendingPathComponent("old-version"))
        let manager = TestFileManager(testTrash: trash, removeAfterReplacement: previous)
        do {
            _ = try await InstallService(fileManager: manager, runningAppURLs: { [] }).install(
                sourceURL: interrupted, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
            ) { _ in }
            throw Failure(description: "Accepted an update that disappeared before backup cleanup")
        } catch InstallServiceError.replaceFailed(_, let message) {
            let remaining = try files.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
            guard let backup = remaining.first(where: { files.fileExists(atPath: $0.appendingPathComponent("old-version").path) })
            else { throw Failure(description: "Lost the previous version") }
            try expect(message.contains(backup.lastPathComponent), "Missing previous version recovery path")
            try expect(files.fileExists(atPath: interrupted.path), "Lost the downloaded update")
        }

        let update = try makeApp(named: "VerifiedUpdate", in: root)
        _ = try makeApp(named: "VerifiedUpdate", in: destination)
        let result = try await service.install(
            sourceURL: update, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
        ) { _ in }
        try expect(result.sourceCleanup == .trashed && result.warnings.isEmpty, "Could not verify a successful update")
    }

    private static func testDeferredBackupCleanup(in root: URL) async throws {
        enum Change: CaseIterable { case removed, nestedEdit, cancelled, replacedBackup }
        for change in Change.allCases {
            let fixture = root.appendingPathComponent("BeforeCleanup-\(change)", isDirectory: true)
            let destination = fixture.appendingPathComponent("Install", isDirectory: true)
            let trash = fixture.appendingPathComponent("TestTrash", isDirectory: true)
            let saved = fixture.appendingPathComponent("Saved.app", isDirectory: true)
            let source = try makeApp(named: "NestedUpdate", in: fixture)
            let installed = try makeApp(named: "NestedUpdate", in: destination)
            try files.createDirectory(at: trash, withIntermediateDirectories: false)
            try Data().write(to: installed.appendingPathComponent("old-version"))
            let path = "Contents/Frameworks/Example.framework/Versions/A/Resources/Value"
            let resource = source.appendingPathComponent(path)
            try files.createDirectory(at: resource.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("first".utf8).write(to: resource)
            let service = InstallService(fileManager: TestFileManager(testTrash: trash), runningAppURLs: { [] })
            let task = Task {
                try await service.install(
                    sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
                ) { step in
                    guard step == "Cleaning up download" else { return }
                    switch change {
                    case .removed:
                        try? files.removeItem(at: installed)
                    case .nestedEdit:
                        try? Data("other".utf8).write(to: installed.appendingPathComponent(path))
                    case .cancelled:
                        withUnsafeCurrentTask { $0?.cancel() }
                    case .replacedBackup:
                        let entries = try? files.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
                        if let backup = entries?.first(where: { $0.lastPathComponent != installed.lastPathComponent }) {
                            try? files.moveItem(at: backup, to: saved)
                            try? files.copyItem(at: saved, to: backup)
                            try? Data().write(to: backup.appendingPathComponent("other-file"))
                        }
                    }
                }
            }
            let result = try await task.value
            let entries = try files.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
            guard let backup = entries.first(where: { files.fileExists(atPath: $0.appendingPathComponent("old-version").path) })
            else { throw Failure(description: "Discarded the previous version during \(change)") }
            try expect(result.warnings.contains { $0.contains(backup.lastPathComponent) }, "Missing recovery path for \(change)")
            if change == .replacedBackup {
                try expect(files.fileExists(atPath: backup.appendingPathComponent("other-file").path), "Lost a replacement backup")
                try expect(files.fileExists(atPath: saved.path), "Backup replacement fixture did not run")
            } else {
                try expect(result.sourceCleanup == (change == .cancelled ? .kept : .failed), "Wrong cleanup after \(change)")
                try expect(try Data(contentsOf: resource) == Data("first".utf8), "Lost the download after \(change)")
                try expect(try files.contentsOfDirectory(atPath: trash.path).isEmpty, "Unexpected removal after \(change)")
            }
        }
    }

    private static func testDestinationIdentity(in root: URL) async throws {
        let folder = root.appendingPathComponent("Identity", isDirectory: true)
        let source = try makeApp(named: "SameName", in: root)
        let destination = try makeApp(named: "SameName", in: folder)
        let marker = destination.appendingPathComponent("original")
        try Data().write(to: marker)
        let info = source.appendingPathComponent("Contents/Info.plist")
        func setIdentifier(_ identifier: String?) throws {
            var metadata = ["CFBundleExecutable": "SameName", "CFBundlePackageType": "APPL"]
            metadata["CFBundleIdentifier"] = identifier
            let plist = try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            try plist.write(to: info)
        }

        let service = InstallService(fileManager: files, runningAppURLs: { [] })
        try setIdentifier("test.another.SameName")
        do {
            _ = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: true
            ) { _ in }
            throw Failure(description: "Replaced an unrelated same-name app")
        } catch InstallServiceError.replaceFailed(_, let reason) {
            try expect(reason.contains("bundle identifiers"), "Missing identifier mismatch explanation")
            try expect(files.fileExists(atPath: marker.path), "Removed the unrelated app")
            try expect(files.fileExists(atPath: source.path), "Cleaned up a rejected installer")
        }

        // Case-only change, incoming missing ID, and existing missing ID respectively.
        for id in ["TEST.POPPY.SAMENAME", nil, "test.poppy.SameName"] {
            try setIdentifier(id)
            _ = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: false
            ) { _ in }
            try expect(!files.fileExists(atPath: marker.path), "Rejected a compatible update")
            try Data().write(to: marker)
        }

        let updatedInfo = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": "SameName", "CFBundleIdentifier": "test.poppy.SameName",
                               "CFBundlePackageType": "APPL", "CFBundleVersion": "2"],
            format: .xml, options: 0
        )
        // Rewriting the staged identifier after validation must not replace
        // the installed app or change the identity recorded in history.
        let changedStaging = InstallService(fileManager: files, runningAppURLs: {
            if let directory = TestFileManager.stagingDirectories.withLock({ $0.last }) {
                let staged = directory.appendingPathComponent("SameName.app/Contents/Info.plist")
                let modified = ["CFBundleExecutable": "SameName", "CFBundlePackageType": "APPL"]
                try? PropertyListSerialization.data(fromPropertyList: modified, format: .xml, options: 0).write(to: staged)
            }
            return []
        })
        do {
            _ = try await changedStaging.install(
                sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: false
            ) { _ in }
            throw Failure(description: "Replaced an app with a changed staged bundle")
        } catch InstallServiceError.copyFailed(let message) {
            try expect(message.contains("staged app changed") && files.fileExists(atPath: marker.path),
                       "The original app was not preserved after staging changed")
        }
        let resources = destination.appendingPathComponent("Contents/Resources/en.lproj", isDirectory: true)
        try files.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: resources.appendingPathComponent("Labels.strings"))
        let updates = [
            ("Contents/Info.plist", updatedInfo),
            ("Contents/MacOS/SameName", Data("concurrent updater".utf8)),
            ("Contents/Resources/en.lproj/Labels.strings", Data("external edit".utf8))
        ]
        for (path, data) in updates {
            let file = destination.appendingPathComponent(path)
            let updater = InstallService(fileManager: files) {
                try? data.write(to: file)
                return []
            }
            do {
                _ = try await updater.install(
                    sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: false
                ) { _ in }
                throw Failure(description: "Missed a concurrent edit to \(path)")
            } catch InstallServiceError.replaceFailed(_, let message) {
                try expect(message.contains("destination changed"), "Unexpected failure for \(path)")
                try expect(try Data(contentsOf: file) == data, "Overwrote the concurrent edit to \(path)")
            }
        }

        let rewrittenSource = InstallService(fileManager: files) {
            try? updatedInfo.write(to: info)
            return []
        }
        do {
            _ = try await rewrittenSource.install(
                sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: true
            ) { _ in }
            throw Failure(description: "Ignored a source metadata change before replacing")
        } catch InstallServiceError.missingFile {
            try expect(files.fileExists(atPath: marker.path), "Changed the destination after the installer changed")
        }

        // Require the physical identity check, independent of a bundle identifier conflict.
        try setIdentifier(nil)
        let replacement = try makeApp(named: "Concurrent", in: root)
        let previous = folder.appendingPathComponent("Previous.app")
        let raced = InstallService(fileManager: files) {
            try? files.moveItem(at: destination, to: previous)
            try? files.moveItem(at: replacement, to: destination)
            return []
        }
        do {
            _ = try await raced.install(
                sourceURL: source, kind: .appBundle, installDirectory: folder, deleteAfterInstall: false
            ) { _ in }
            throw Failure(description: "Overwrote a concurrent installation")
        } catch InstallServiceError.replaceFailed {
            let executable = destination.appendingPathComponent("Contents/MacOS/Concurrent")
            try expect(files.fileExists(atPath: executable.path), "Lost the concurrent installation")
        }
    }

    private static func testNestedChanges(in root: URL) async throws {
        let source = try makeApp(named: "Resources", in: root)
        let resources = source.appendingPathComponent("Contents/Resources/Deep", isDirectory: true)
        try files.createDirectory(at: resources, withIntermediateDirectories: true)
        let resource = resources.appendingPathComponent(".hidden")
        try Data("first".utf8).write(to: resource)
        let external = root.appendingPathComponent("external")
        try Data("outside".utf8).write(to: external)
        try files.createSymbolicLink(at: resources.appendingPathComponent("Cycle"), withDestinationURL: source)
        try files.createSymbolicLink(at: resources.appendingPathComponent("Link"), withDestinationURL: external)

        let initial = try AppBundleFingerprint.read(at: source)
        try Data("external edit".utf8).write(to: external)
        try expect(try AppBundleFingerprint.read(at: source) == initial, "Scanned through a symbolic link")
        let destination = root.appendingPathComponent("ResourcesInstall", isDirectory: true)
        let trash = root.appendingPathComponent("ResourcesTrash", isDirectory: true)
        try files.createDirectory(at: trash, withIntermediateDirectories: false)
        let service = InstallService(fileManager: TestFileManager(testTrash: trash))
        do {
            _ = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
            ) { step in
                if step.hasPrefix("Copying") { try? Data("second".utf8).write(to: resource) }
            }
            throw Failure(description: "Staged an edited bundle")
        } catch InstallServiceError.missingFile {
            try expect(try files.contentsOfDirectory(atPath: destination.path).isEmpty, "Installed an edited bundle")
        }

        let result = try await service.install(
            sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: true
        ) { step in
            if step == "Cleaning up download" { try? Data("third".utf8).write(to: resource) }
        }
        try expect(result.sourceCleanup == .failed, "Cleanup did not notice a nested edit")
        try expect(try Data(contentsOf: resource) == Data("third".utf8), "Lost the edited resource")
        let installed = result.appURL.appendingPathComponent("Contents/Resources/Deep/.hidden")
        try expect(try Data(contentsOf: installed) == Data("second".utf8), "Changed the committed copy")

        let scan = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try AppBundleFingerprint.read(at: source)
        }
        do {
            _ = try await scan.value
            throw Failure(description: "Ignored a cancelled bundle scan")
        } catch is CancellationError {
            // Expected.
        }

        // Cancel inside a running walk so a check only at the start or end
        // cannot pass this test. The fixture has several more entries.
        let interrupted = Task.detached {
            var visited = 0
            do {
                _ = try AppBundleFingerprint.read(at: source) { count in
                    visited = count
                    if count == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                }
                return 0
            } catch is CancellationError {
                return visited
            }
        }
        try expect(try await interrupted.value == 3, "Continued traversing a cancelled bundle")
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

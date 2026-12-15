import Foundation
import Synchronization

// Allocate every temporary folder inside the fixture. The real file manager
// removes the entire fixture when the test finishes, including injected leftovers.
private nonisolated final class CleanupFiles: FileManager, @unchecked Sendable {
    let root: URL
    let cancelAtStaging: Bool
    let attemptedRemoval = Mutex(false)
    var staging: URL { root.appendingPathComponent("Staging", isDirectory: true) }
    override var temporaryDirectory: URL { root }

    init(root: URL, cancelAtStaging: Bool = false) {
        self.root = root
        self.cancelAtStaging = cancelAtStaging
        super.init()
    }

    override func url(
        for directory: SearchPathDirectory, in domain: SearchPathDomainMask,
        appropriateFor url: URL?, create: Bool
    ) throws -> URL {
        guard directory == .itemReplacementDirectory else { throw CocoaError(.fileWriteUnknown) }
        try createDirectory(at: staging, withIntermediateDirectories: false)
        if cancelAtStaging { withUnsafeCurrentTask { $0?.cancel() } }
        return staging
    }

    func refuseRemoval(_ directory: Int32) throws {
        attemptedRemoval.withLock { $0 = true }
        throw CocoaError(.fileWriteNoPermission)
    }
    override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

@main
struct InstallCleanupTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let files = FileManager.default

    static func main() async {
        do {
            let root = files.temporaryDirectory.appendingPathComponent("PoppyCleanup-\(UUID())", isDirectory: true)
                .standardizedFileURL
            try files.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: root) }
            try await testArchive(in: root)
            try await testStagingOwnership(in: root)
            try await testSwapDuringRemoval(in: root)
            try await testStore(in: root, cancelled: true)
            try await testStore(in: root, cancelled: false)
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func testArchive(in root: URL) async throws {
        let sample = try makeApp(in: root)
        let archive = root.appendingPathComponent("Sample.zip")
        let result = try await Shell.run("/usr/bin/ditto", arguments: ["-ck", "--keepParent", sample.path, archive.path])
        guard result.status == 0 else { throw Failure(description: "Could not create test ZIP") }

        for running in [false, true] {
            let workspace = root.appendingPathComponent(running ? "Blocked" : "Successful", isDirectory: true)
            let destination = workspace.appendingPathComponent("Install", isDirectory: true)
            try files.createDirectory(at: workspace, withIntermediateDirectories: false)
            let manager = CleanupFiles(root: workspace)
            let active = running ? [try makeApp(in: destination)] : []
            let service = InstallService(
                fileManager: manager, runningAppURLs: { active }, clearTemporaryDirectory: manager.refuseRemoval
            )
            let diagnostics: String
            do {
                let installed = try await service.install(
                    sourceURL: archive, kind: .zipArchive, installDirectory: destination, deleteAfterInstall: false
                ) { _ in }
                guard !running, installed.warnings.count == 2, files.fileExists(atPath: installed.appURL.path) else {
                    throw Failure(description: "Lost a successful placement or a cleanup warning")
                }
                diagnostics = installed.warnings.joined(separator: " ")
            } catch let error as InstallCleanupFailure {
                guard running, case InstallServiceError.appRunning = error.cause,
                      error.localizedDescription.contains(error.cause.localizedDescription) else {
                    throw Failure(description: "Cleanup hid the original install error")
                }
                diagnostics = error.localizedDescription
            }
            let folders = try files.contentsOfDirectory(atPath: workspace.path)
            guard let extraction = folders.first(where: { $0.hasPrefix("Poppy-") }),
                  diagnostics.contains(workspace.appendingPathComponent(extraction).path),
                  diagnostics.contains(manager.staging.path), files.fileExists(atPath: archive.path) else {
                throw Failure(description: "Missing temporary paths or original archive")
            }
        }
    }

    private static func testStagingOwnership(in root: URL) async throws {
        for replaced in [true, false] {
            let workspace = root.appendingPathComponent(replaced ? "Reused" : "Gone", isDirectory: true)
            let destination = workspace.appendingPathComponent("Install", isDirectory: true)
            let source = try makeApp(in: workspace)
            let existing = try makeApp(in: destination)
            let manager = CleanupFiles(root: workspace)
            let moved = workspace.appendingPathComponent("Moved", isDirectory: true)
            let service = InstallService(fileManager: manager, runningAppURLs: {
                try? files.moveItem(at: manager.staging, to: moved)
                if replaced { try? files.createDirectory(at: manager.staging, withIntermediateDirectories: false) }
                return [existing]
            }, clearTemporaryDirectory: manager.refuseRemoval)
            do {
                _ = try await service.install(
                    sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: false
                ) { _ in }
                throw Failure(description: "Replaced a running app")
            } catch let error as InstallCleanupFailure where replaced {
                guard case InstallServiceError.appRunning = error.cause, error.warning.contains(manager.staging.path) else {
                    throw Failure(description: "Lost the original error or replaced folder warning")
                }
            } catch InstallServiceError.appRunning where !replaced {
                // A folder that is already gone needs no cleanup warning.
            }
            guard !manager.attemptedRemoval.withLock({ $0 }), files.fileExists(atPath: moved.path),
                  files.fileExists(atPath: manager.staging.path) == replaced else {
                throw Failure(description: "Attempted to remove an unowned staging directory")
            }
        }
    }

    private static func testSwapDuringRemoval(in root: URL) async throws {
        enum Race: CaseIterable, Sendable { case directory, link, failure }
        for race in Race.allCases {
            let workspace = root.appendingPathComponent("Race-\(race)", isDirectory: true)
            let destination = workspace.appendingPathComponent("Install", isDirectory: true)
            let source = try makeApp(in: workspace)
            let manager = CleanupFiles(root: workspace)
            let moved = workspace.appendingPathComponent("Moved", isDirectory: true)
            let external = workspace.appendingPathComponent("External", isDirectory: true)
            let path = "Subfolder/item"
            let sentinel = Data("keep this".utf8)
            try files.createDirectory(at: external.appendingPathComponent("Subfolder"), withIntermediateDirectories: true)
            try sentinel.write(to: external.appendingPathComponent(path))
            let service = InstallService(fileManager: manager, runningAppURLs: { [] }, clearTemporaryDirectory: { directory in
                let files = FileManager.default
                try files.createDirectory(at: manager.staging.appendingPathComponent("Subfolder"), withIntermediateDirectories: false)
                try Data([1]).write(to: manager.staging.appendingPathComponent(path))
                try files.createSymbolicLink(at: manager.staging.appendingPathComponent("link"), withDestinationURL: external)
                var swapped = false
                try InstallService.removeTemporaryContents(directory) {
                    // Replace the root *during* the walk, after reading an entry.
                    guard !swapped else { return }
                    swapped = true
                    try files.moveItem(at: manager.staging, to: moved)
                    if case .link = race {
                        try files.createSymbolicLink(at: manager.staging, withDestinationURL: external)
                    } else {
                        try files.copyItem(at: external, to: manager.staging)
                    }
                    if case .failure = race { throw CocoaError(.fileWriteNoPermission) }
                }
            })
            let result = try await service.install(
                sourceURL: source, kind: .appBundle, installDirectory: destination, deleteAfterInstall: false
            ) { _ in }
            guard try Data(contentsOf: manager.staging.appendingPathComponent(path)) == sentinel,
                  try Data(contentsOf: external.appendingPathComponent(path)) == sentinel,
                  try files.contentsOfDirectory(atPath: moved.path).isEmpty == (race != .failure),
                  result.warnings.contains(where: { $0.contains(moved.lastPathComponent) }) else {
                throw Failure(description: "Lost the moved folder's recovery path or removed an unrelated file during \(race)")
            }
        }
    }

    private static func testStore(in root: URL, cancelled: Bool) async throws {
        let workspace = root.appendingPathComponent(cancelled ? "Cancelled" : "Failed", isDirectory: true)
        let downloads = workspace.appendingPathComponent("Downloads", isDirectory: true)
        let destination = workspace.appendingPathComponent("Install", isDirectory: true)
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        let manager = CleanupFiles(root: workspace, cancelAtStaging: cancelled)
        let image = downloads.appendingPathComponent("Sample.dmg")
        let warning = "Test image cleanup failed at \(image.path)"
        if cancelled {
            _ = try makeApp(in: downloads)
        } else {
            try Data("inert fixture".utf8).write(to: image)
        }
        // A mount error would normally trigger an automatic retry. The cleanup
        // failure must keep it from starting a second install. Never run hdiutil.
        let diskImages = DiskImageService(temporaryDirectory: workspace) { _, _ in
            throw InstallCleanupFailure(cause: InstallServiceError.attachFailed("test"), warning: warning)
        }
        let installer = InstallService(
            fileManager: manager, diskImages: diskImages,
            runningAppURLs: { [] }, clearTemporaryDirectory: manager.refuseRemoval
        )
        let suite = "PoppyCleanupTests.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(downloads.path, forKey: "watchedFolderPath")
        defaults.set(destination.path, forKey: "installFolderPath")
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)
        let store = InstallStore(defaults: defaults, modelContext: nil, installer: installer)
        defer { _ = store.cancelForTermination() }
        store.setWatchedFolder(downloads)
        try await waitUntil { store.readyItems.count == 1 }
        store.installNow(store.readyItems[0])
        try await waitUntil { !store.records.isEmpty }
        let detail = cancelled ? manager.staging.path : warning
        guard store.records.first?.result == (cancelled ? .cancelled : .failed),
              store.records.first?.detail.contains(detail) == true,
              store.diagnosticLogEntries.contains(where: { $0.message.contains(detail) }),
              !store.diagnosticLogEntries.contains(where: { $0.message.contains("Install read failed") }) else {
            throw Failure(description: "Cleanup changed the outcome, lost diagnostics, or triggered a retry")
        }
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard .now < deadline else { throw Failure(description: "Timed out waiting for install state") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func makeApp(in root: URL) throws -> URL {
        let app = root.appendingPathComponent("Sample.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let executable = contents.appendingPathComponent("MacOS/Sample")
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "Sample", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data("inert fixture".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }
}

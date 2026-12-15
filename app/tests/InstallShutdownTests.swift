import AppKit
import Synchronization

// Pause the real installer as it starts staging, then again in its cleanup defer.
// Both directories and the app fixtures live inside the isolated test folder.
private nonisolated final class StagingFileManager: FileManager, @unchecked Sendable {
    enum Phase { case idle, staging, cleanup }
    let staging: URL
    private let phase = Mutex(Phase.idle)
    private let resume = DispatchSemaphore(value: 0)

    init(in root: URL) {
        staging = root.appendingPathComponent("Staging", isDirectory: true)
        super.init()
    }

    override func url(
        for directory: SearchPathDirectory, in domain: SearchPathDomainMask,
        appropriateFor url: URL?, create: Bool
    ) throws -> URL {
        guard directory == .itemReplacementDirectory else {
            return try super.url(for: directory, in: domain, appropriateFor: url, create: create)
        }
        try createDirectory(at: staging, withIntermediateDirectories: false)
        pause(at: .staging)
        return staging
    }

    func clearTemporaryDirectory(_ directory: Int32) throws {
        pause(at: .cleanup)
        try InstallService.removeTemporaryContents(directory)
    }

    private func pause(at current: Phase) {
        precondition(!Thread.isMainThread)
        phase.withLock { $0 = current }
        precondition(resume.wait(timeout: .now() + 10) == .success)
    }

    func waitFor(_ expected: Phase) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while phase.withLock({ $0 }) != expected {
            precondition(ContinuousClock.now < deadline, "Installer did not reach \(expected)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func proceed() { resume.signal() }
}

@main
struct InstallShutdownTests {
    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("PoppyShutdown-\(UUID())", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let destination = root.appendingPathComponent("Install", isDirectory: true)
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        let first = downloads.appendingPathComponent("First.app", isDirectory: true)
        let next = downloads.appendingPathComponent("Next.app", isDirectory: true)
        for url in [first, next] {
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            let executable = contents.appendingPathComponent("MacOS/Sample")
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            let info = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "Sample"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            try Data("inert".utf8).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            precondition(AppBundleMetadata.executableURL(in: url) != nil)
        }

        let suite = "PoppyTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(downloads.path, forKey: "watchedFolderPath")
        defaults.set(destination.path, forKey: "installFolderPath")
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)

        let idle = InstallStore(defaults: defaults, modelContext: nil)
        idle.start()
        let initialScan = idle.folderScan
        idle.didDetectInstaller(
            first, inspected: InstallerFileSnapshot.read(at: first), contents: try AppBundleFingerprint.read(at: first)
        )
        precondition(idle.currentJob?.state == .awaitingApproval)
        let immediate = InstallTerminationController { preconditionFailure("Idle quit must not reply later") }
        precondition(immediate.requestTermination(of: idle) == .terminateNow)
        await initialScan?.value
        precondition(initialScan?.isCancelled == true && idle.folderScan == nil && idle.readyItems.isEmpty)
        precondition(idle.currentJob == nil && !idle.isWatching)
        idle.start()
        idle.didDetectInstaller(
            next, inspected: InstallerFileSnapshot.read(at: next), contents: try AppBundleFingerprint.read(at: next)
        )
        idle.promptForLatestInstallableInWatchedFolder()
        idle.simulateNotification(.awaitingApproval)
        precondition(!idle.isWatching && idle.currentJob == nil && idle.simulatedJob == nil)

        // A quit immediately after clicking Install can precede the first worker turn.
        let starting = InstallStore(defaults: defaults, modelContext: nil)
        starting.start()
        await starting.folderScan?.value
        starting.readyItems.forEach { starting.installNow($0) }
        guard let pending = starting.cancelForTermination() else {
            preconditionFailure("A scheduled install must also be cancelled")
        }
        await pending.value
        precondition(pending.isCancelled && starting.currentJob == nil)
        precondition(starting.records.count == 1 && starting.records.first?.result == .cancelled)

        for switchFolder in [false, true] {
            defaults.set(downloads.path, forKey: "watchedFolderPath")
            let staging = StagingFileManager(in: root)
            let installer = InstallService(
                fileManager: staging, runningAppURLs: { [] }, clearTemporaryDirectory: staging.clearTemporaryDirectory
            )
            let store = InstallStore(defaults: defaults, modelContext: nil, installer: installer) { _ in
                preconditionFailure("A stale menu must not delete an installer during shutdown")
            }
            store.start()
            await store.folderScan?.value
            let items = store.readyItems.sorted { $0.url.path < $1.url.path }
            precondition(items.count == 2)
            store.installNow(items[0])
            store.installNow(items[1])
            try await staging.waitFor(.staging)
            if switchFolder {
                // Changing folders hides the prompt before its worker has finished.
                store.setWatchedFolder(destination)
                precondition(store.currentJob == nil)
            }

            var replies = 0
            let termination = InstallTerminationController {
                precondition(!files.fileExists(atPath: staging.staging.path), "Quit preceded cleanup")
                precondition(store.records.count == 1 && store.records.first?.result == .cancelled)
                replies += 1
            }
            precondition(termination.requestTermination(of: store) == .terminateLater)
            guard let work = store.cancelForTermination() else {
                preconditionFailure("Quit must wait for the active install even if its prompt is gone")
            }
            precondition(work.isCancelled)
            precondition(!store.isWatching && store.currentJob == nil && replies == 0)
            store.installNow(items[1])
            store.cleanup(items[0])
            staging.proceed()
            try await staging.waitFor(.cleanup)
            precondition(termination.requestTermination(of: store) == .terminateLater)
            precondition(store.cancelForTermination() == work && replies == 0)
            staging.proceed()
            await work.value
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while replies == 0 {
                precondition(ContinuousClock.now < deadline, "Quit never replied after cleanup")
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(replies == 1 && store.currentJob == nil && store.cancelForTermination() == nil)
            store.installNow(items[1])
            precondition(store.currentJob == nil)
            precondition(files.fileExists(atPath: first.path) && files.fileExists(atPath: next.path))
            let installed = try files.contentsOfDirectory(atPath: destination.path)
            precondition(installed.isEmpty)
        }
        print("Install shutdown tests passed")
    }
}

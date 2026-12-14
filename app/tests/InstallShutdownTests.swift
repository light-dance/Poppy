import Foundation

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
            try files.createDirectory(at: url, withIntermediateDirectories: false)
        }

        let suite = "PoppyTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(downloads.path, forKey: "watchedFolderPath")
        defaults.set(destination.path, forKey: "installFolderPath")
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)

        let idle = InstallStore(defaults: defaults, modelContext: nil)
        idle.start()
        idle.didDetectInstaller(first)
        precondition(idle.currentJob?.state == .awaitingApproval)
        precondition(idle.cancelForTermination() == nil)
        precondition(idle.currentJob == nil && !idle.isWatching)
        idle.start()
        idle.didDetectInstaller(next)
        idle.promptForLatestInstallableInWatchedFolder()
        idle.simulateNotification(.awaitingApproval)
        precondition(!idle.isWatching && idle.currentJob == nil && idle.simulatedJob == nil)

        for switchFolder in [false, true] {
            defaults.set(downloads.path, forKey: "watchedFolderPath")
            let store = InstallStore(defaults: defaults, modelContext: nil) { _ in
                preconditionFailure("A stale menu must not delete an installer during shutdown")
            }
            store.start()
            let items = store.readyItems.sorted { $0.url.path < $1.url.path }
            precondition(items.count == 2)
            // Cancel before yielding so no fixture can be launched or installed.
            store.installNow(items[0])
            store.installNow(items[1])
            if switchFolder {
                // Changing folders hides the prompt before its worker has finished.
                store.setWatchedFolder(destination)
                precondition(store.currentJob == nil)
            }

            guard let work = store.cancelForTermination() else {
                preconditionFailure("Quit must wait for the active install even if its prompt is gone")
            }
            precondition(work.isCancelled)
            precondition(store.cancelForTermination() == work)
            precondition(!store.isWatching && store.currentJob == nil)
            store.installNow(items[1])
            store.cleanup(items[0])
            await work.value
            precondition(store.records.count == 1 && store.records.first?.result == .cancelled)
            precondition(store.currentJob == nil && store.cancelForTermination() == nil)
            store.installNow(items[1])
            precondition(store.currentJob == nil)
            precondition(files.fileExists(atPath: first.path) && files.fileExists(atPath: next.path))
            let installed = try files.contentsOfDirectory(atPath: destination.path)
            precondition(installed.isEmpty)
        }
        print("Install shutdown tests passed")
    }
}

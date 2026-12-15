import AppKit

@main
struct WatcherRecoveryTests {
    private struct Failure: Error {
        let message: String
    }

    static func main() async throws {
        let files = FileManager.default
        let suite = "PoppyWakeTests-\(UUID())"
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let original = root.appendingPathComponent("Original/Downloads", isDirectory: true)
        let replacement = root.appendingPathComponent("Replacement/Downloads", isDirectory: true)
        let link = root.appendingPathComponent("Current", isDirectory: false)
        try files.createDirectory(at: original, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: replacement, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: original.deletingLastPathComponent())

        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(link.appendingPathComponent("Downloads").path, forKey: "watchedFolderPath")
        defaults.set(root.appendingPathComponent("Install").path, forKey: "installFolderPath")
        defaults.set(false, forKey: AutoInstallDetectedApplications.storageKey)
        let store = InstallStore(defaults: defaults, modelContext: nil)
        store.start()
        defer { store.stop() }

        let workspace = NotificationCenter()
        let application = NotificationCenter()
        var recoveries = 0
        let observation = AppLifecycleController.observeWakeAndActivation(
            workspace: workspace, application: application
        ) {
            recoveries += 1
            store.reconcileWatcherAfterWake()
        }
        defer { observation.cancel() }

        // Pause after a wake signal but before it can be delivered. Exercise all
        // four routes independently using private centers and no actual app.
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        store.stop()
        try await eventually("Missing wake") { recoveries == 1 }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await eventually("Missing screen wake") { recoveries == 2 }
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        try await eventually("Missing session activation") { recoveries == 3 }
        try Data([1]).write(to: original.appendingPathComponent("While paused.dmg"))
        for _ in 0..<10 {
            application.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        }
        try await eventually("Expected one foreground check") { recoveries == 4 }
        precondition(!store.isWatching && store.currentJob == nil)

        store.start()
        application.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await eventually("Missing foreground check after resume") { recoveries == 5 }
        precondition(store.isWatching && store.currentJob == nil)

        try Data([2]).write(to: replacement.appendingPathComponent("During sleep.dmg"))
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: replacement.deletingLastPathComponent())
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        application.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await eventually("Reconnected watcher missed a download") {
            store.currentJob?.sourceURL.lastPathComponent == "During sleep.dmg"
        }
        precondition(recoveries == 6, "The wake burst triggered multiple checks")
        let messages = store.diagnosticLogEntries.map(\.message)
        precondition(messages.filter { $0.hasPrefix("Starting watcher") }.count == 2)
        precondition(messages.filter { $0.hasPrefix("Reconnected watcher") }.count == 1)
        print("Watcher recovery tests passed")
    }

    private static func eventually(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard .now < deadline else { throw Failure(message: message) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

import Foundation

@main
@MainActor
struct DownloadsWatcherTests {
    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let folder = root.appendingPathComponent("Watch", isDirectory: true)
        var detected: [String] = []
        var changes = 0
        var log: [String] = []
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { detected.append($0.lastPathComponent) },
            onChanged: { changes += 1 },
            onLog: { log.append($0) }
        )
        defer { watcher.stop() }

        // A disconnected drive can be missing when Poppy starts.
        watcher.start()
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appendingPathComponent("Existing.dmg"))
        try await eventually("Folder did not reconnect") { changes > 0 }
        precondition(detected.isEmpty, "Initial contents should not trigger install prompts")

        // Cancellation of the old event source must not close the new descriptor.
        watcher.start()
        watcher.start()
        try await Task.sleep(for: .milliseconds(100))
        try Data([2]).write(to: folder.appendingPathComponent("New.dmg"))
        try await eventually("Watcher stopped responding after a restart") { detected == ["New.dmg"] }

        let previousChanges = changes
        try files.moveItem(at: folder, to: root.appendingPathComponent("Old", isDirectory: true))
        try await eventually("Watcher did not notice a moved folder") { changes > previousChanges }
        let afterMove = changes
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try await eventually("Watcher did not reopen the configured folder") { changes > afterMove }
        try Data([3]).write(to: folder.appendingPathComponent("After move.dmg"))
        try await eventually("Installer missed after folder recreation") {
            detected == ["New.dmg", "After move.dmg"]
        }

        // Leave a failed ZIP read waiting to retry, then switch away from this watcher.
        try Data([4]).write(to: folder.appendingPathComponent("Incomplete.zip"))
        try await eventually("ZIP inspection did not run") {
            log.contains { $0.contains("Zip inspection failed") }
        }
        watcher.stop()
        let stoppedCount = log.count
        try Data([5]).write(to: folder.appendingPathComponent("Ignored.dmg"))
        try await Task.sleep(for: .milliseconds(1_200))
        precondition(log.count == stoppedCount, "A stopped watcher retried a stale ZIP")
        precondition(detected == ["New.dmg", "After move.dmg"])
    }

    private static func eventually(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            precondition(ContinuousClock.now < deadline, message)
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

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

        try checkFileSnapshots(in: root)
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

        try files.createDirectory(at: folder.appendingPathComponent("Folder.dmg"), withIntermediateDirectories: false)
        try Data([6]).write(to: folder.appendingPathComponent("File.app"))
        try files.createSymbolicLink(
            at: folder.appendingPathComponent("Link.dmg"),
            withDestinationURL: folder.appendingPathComponent("After move.dmg")
        )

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

    private static func checkFileSnapshots(in root: URL) throws {
        let files = FileManager.default
        let disk = root.appendingPathComponent("Sample.DMG")
        let archive = root.appendingPathComponent("Sample.zip")
        let app = root.appendingPathComponent("Sample.app", isDirectory: true)
        try files.createDirectory(at: app, withIntermediateDirectories: false)
        try Data([1]).write(to: archive)
        try Data([2]).write(to: disk)
        precondition(InstallableKind.recognized(at: disk) == .diskImage)
        precondition(InstallableKind.recognized(at: archive) == .zipArchive)
        precondition(InstallableKind.recognized(at: app) == .appBundle)

        let link = root.appendingPathComponent("Shortcut.app", isDirectory: true)
        try files.createSymbolicLink(at: link, withDestinationURL: app)
        for url in [link, URL(fileURLWithPath: link.path + "/"), URL(fileURLWithPath: link.path + "//")] {
            precondition(InstallerFileSnapshot.read(at: url)?.isDirectory == false)
            precondition(InstallableKind.recognized(at: url) == nil)
        }

        // Keep the same URL with prefetched metadata through a write and an atomic replacement.
        let cached = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
            .first { $0.lastPathComponent == disk.lastPathComponent }!
        let original = InstallerFileSnapshot.read(at: cached)!
        let handle = try FileHandle(forWritingTo: disk)
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        let written = InstallerFileSnapshot.read(at: cached)!
        precondition(original.size == 1 && written.size == 3 && original.identity == written.identity)
        try Data([4, 5, 6]).write(to: disk, options: .atomic)
        let replaced = InstallerFileSnapshot.read(at: cached)!
        precondition(written.identity != replaced.identity && written.size == replaced.size)
    }

    private static func eventually(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            precondition(ContinuousClock.now < deadline, message)
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

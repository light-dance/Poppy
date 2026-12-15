import Foundation
import Synchronization

private nonisolated final class QueueClock: Clock {
    typealias Instant = ContinuousClock.Instant
    private let time = Mutex(Instant.now)
    private let pause = Mutex((hold: false, sleeping: false))
    var isWaiting: Bool { pause.withLock { $0.sleeping } }
    var now: Instant { time.withLock { $0 } }
    var minimumResolution: Duration { .nanoseconds(1) }

    func holdRetries(_ hold: Bool) {
        pause.withLock { $0.hold = hold }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        pause.withLock { $0.sleeping = true }
        defer { pause.withLock { $0.sleeping = false } }
        while pause.withLock({ $0.hold }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        time.withLock { $0 = deadline }
    }
}

@main
struct DiscardedInstallProgressTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do {
            try await run(watching: true)
            try await run(watching: false)
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func run(watching: Bool) async throws {
        let files = FileManager.default
        let suite = "PoppyQueueProgress-\(UUID())"
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(suite, isDirectory: true)
        let inbox = root.appendingPathComponent("Downloads", isDirectory: true)
        let first = inbox.appendingPathComponent("First.dmg")
        let second = inbox.appendingPathComponent("Second.dmg")
        let third = inbox.appendingPathComponent("Third.dmg")
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        for file in [first, second, third] { try Data([1]).write(to: file) }
        let app = inbox.appendingPathComponent("Queued.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Queued")
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "Queued", "CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.queued"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("inert".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(inbox.path, forKey: "watchedFolderPath")
        defaults.set(root.appendingPathComponent("Install").path, forKey: "installFolderPath")
        defaults.set(false, forKey: AutoInstallDetectedApplications.storageKey)
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)
        let clock = QueueClock()
        let images = DiskImageService(temporaryDirectory: root) { _, _ in
            throw InstallServiceError.attachFailed("Synthetic read failure")
        }
        let store = InstallStore(
            defaults: defaults, modelContext: nil,
            installer: InstallService(diskImages: images, runningAppURLs: { [] }),
            readinessClock: clock, trashInstaller: { _ in throw Failure(description: "Unexpected cleanup") }
        )
        defer { _ = store.cancelForTermination() }
        store.start()
        await store.folderScan?.value
        if !watching { store.stop() }

        func ready(_ url: URL) throws -> InstallableItem {
            guard let item = store.readyItems.first(where: { $0.url.lastPathComponent == url.lastPathComponent }),
                  item.snapshot == InstallerFileSnapshot.read(at: url) else {
                throw Failure(description: "Missing current Ready row for \(url.lastPathComponent), watching=\(watching)")
            }
            return item
        }
        func waitForFailure(_ url: URL) async throws {
            try await wait("No failure for \(url.lastPathComponent)") {
                guard let job = store.currentJob, case .failed = job.state else { return false }
                return job.sourceURL.lastPathComponent == url.lastPathComponent
            }
            await store.folderScan?.value
        }
        func append() throws {
            let writer = try FileHandle(forWritingTo: second)
            defer { try? writer.close() }
            try writer.seekToEnd()
            try writer.write(contentsOf: Data([2]))
        }

        // A queued manual install is skipped if it changed while the first error was visible.
        // Dismissing the failure and an in-place append need not produce any folder events.
        enum Change { case append, unchanged, replace, remove }
        for change in [Change.append, .append, .unchanged, .replace, .remove] {
            let queued = try ready(second)
            store.installNow(try ready(first))
            store.installNow(queued)
            try await waitForFailure(first)
            guard store.installingItems.map(\.url.lastPathComponent) == [second.lastPathComponent] else {
                throw Failure(description: "Missing queued progress before dismissal")
            }
            switch change {
            case .append: try append()
            case .unchanged: break
            case .replace: try Data([3]).write(to: second, options: .atomic)
            case .remove: try files.removeItem(at: second)
            }
            let records = store.records.count
            store.dismissCurrentJob()
            if change == .unchanged {
                try await waitForFailure(second)
                store.dismissCurrentJob()
                continue
            }
            await store.folderScan?.value
            guard store.installingItems.isEmpty, store.records.count == records else {
                throw Failure(description: "Stale queued progress after \(change), watching=\(watching)")
            }
            if change == .remove {
                guard !store.installableItems.contains(where: { $0.url.lastPathComponent == second.lastPathComponent }) else {
                    throw Failure(description: "Removed installer remained in the list")
                }
            } else {
                let updated = try ready(second)
                guard (updated.snapshot.identity == queued.snapshot.identity) == (change == .append) else {
                    throw Failure(description: "Unexpected fixture identity")
                }
            }
            if change == .replace && watching {
                try await wait("Replacement did not receive its own approval") { store.currentJob != nil }
                guard let job = store.currentJob, job.state == .awaitingApproval,
                      job.approvalBehavior == .manual, job.sourceIdentity != queued.snapshot.identity else {
                    throw Failure(description: "The replacement inherited a manual approval")
                }
                store.cancelCurrentInstall()
            }
            guard store.currentJob == nil else { throw Failure(description: "A stale queued install started") }
        }

        // Drop a changed queue entry while another download is still retrying. The
        // remaining install and newly queued row must keep their progress.
        try Data([1]).write(to: second)
        store.setWatchedFolder(inbox)
        await store.folderScan?.value
        clock.holdRetries(true)
        store.installNow(try ready(first))
        store.installNow(try ready(second))
        try await wait("First install never began retrying") { clock.isWaiting }
        try append()
        store.installNow(try ready(third))
        await store.folderScan?.value
        guard Set(store.installingItems.map(\.url.lastPathComponent)) == [first.lastPathComponent, third.lastPathComponent] else {
            throw Failure(description: "Discarding one entry lost another job or left stale progress")
        }
        _ = try ready(second)
        clock.holdRetries(false)
        try await waitForFailure(first)
        store.dismissCurrentJob()
        try await waitForFailure(third)
        store.dismissCurrentJob()

        // Keep the recursive check on the worker. A nested edit can leave the
        // root unchanged, but must still clear Waiting and preserve the source.
        let original = try ready(app)
        store.installNow(try ready(first))
        store.installNow(original)
        try await waitForFailure(first)
        let edited = Data("changed".utf8)
        try edited.write(to: executable)
        guard original.snapshot == InstallerFileSnapshot.read(at: app),
              original.bundleFingerprint != (try AppBundleFingerprint.read(at: app)) else {
            throw Failure(description: "Expected a nested-only change")
        }
        store.dismissCurrentJob()
        try await waitForFailure(app)
        let refreshed = try ready(app)
        guard store.installingItems.isEmpty, refreshed.bundleFingerprint != original.bundleFingerprint,
              try Data(contentsOf: executable) == edited,
              !files.fileExists(atPath: root.appendingPathComponent("Install/Queued.app").path) else {
            throw Failure(description: "Stale bundle progress or install after a nested edit")
        }
        store.dismissCurrentJob()
    }

    private static func wait(_ message: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            guard .now < deadline else { throw Failure(description: message) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

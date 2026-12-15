import Foundation
import Synchronization

/// Hold the first metadata read until the main actor releases it. A synchronous
/// reconnect would hit the timeout before the main actor could run anything.
private nonisolated final class SeedGate: Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let state = Mutex((started: false, timedOut: false))
    var started: Bool { state.withLock { $0.started } }
    var timedOut: Bool { state.withLock { $0.timedOut } }

    func read(_ name: String, relativeTo directory: Int32) throws -> InstallerFileSnapshot? {
        let file = try InstallerFileSnapshot.readIfPresent(name, relativeTo: directory)
        let first = state.withLock {
            let first = !$0.started
            $0.started = true
            return first
        }
        if first, release.wait(timeout: .now() + 4) == .timedOut {
            state.withLock { $0.timedOut = true }
        }
        return file
    }

    func resume() {
        release.signal()
    }
}

@main
struct FirstReconnectTests {
    private enum Scenario: String { case launch, pauseDuringLaunch, wake, timer, restart, remount }
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do {
            async let launch: Void = run(.launch)
            async let pause: Void = run(.pauseDuringLaunch)
            async let wake: Void = run(.wake)
            async let timer: Void = run(.timer)
            async let restart: Void = run(.restart)
            async let remount: Void = run(.remount)
            async let retarget: Void = retargetDuringRegistration()
            _ = try await (launch, pause, wake, timer, restart, remount, retarget)
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func retargetDuringRegistration() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Register-\(UUID())", isDirectory: true)
        let first = root.appendingPathComponent("First", isDirectory: true)
        let second = root.appendingPathComponent("Second", isDirectory: true)
        let link = root.appendingPathComponent("Current", isDirectory: false)
        let folder = link.appendingPathComponent("Downloads", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        for volume in [first, second] {
            let downloads = volume.appendingPathComponent("Downloads", isDirectory: true)
            try files.createDirectory(at: downloads, withIntermediateDirectories: true)
            try Data([1]).write(to: downloads.appendingPathComponent("\(volume.lastPathComponent).dmg"))
        }
        try files.createSymbolicLink(at: link, withDestinationURL: first)
        var switched = false
        var refreshed = false
        var errorDuringSwap: Error?
        var detected = [String]()
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { refreshed = true },
            onLog: { message in
                // Change a parent after the worker returns but before the registration
                // handler runs. Neither Downloads directory emits a rename event.
                guard !switched, message.hasPrefix("Seeded") else { return }
                switched = true
                do {
                    try files.removeItem(at: link)
                    try files.createSymbolicLink(at: link, withDestinationURL: second)
                } catch { errorDuringSwap = error }
            }
        )
        watcher.start(preparingInBackground: true)
        defer { watcher.stop() }
        try await wait("Never connected to the replacement folder") { refreshed || errorDuringSwap != nil }
        if let errorDuringSwap { throw errorDuringSwap }
        guard switched else { throw Failure(description: "Published a directory before registering it") }
        try Data([2]).write(to: folder.appendingPathComponent("Fresh.dmg"))
        try await wait("No first arrival in the replacement folder") { detected.contains("Fresh.dmg") }
        try Data([3]).write(to: folder.appendingPathComponent("Later.dmg"))
        try await wait("Still watching the original directory") { detected.contains("Later.dmg") || detected.count > 1 }
        guard detected == ["Fresh.dmg", "Later.dmg"] else {
            throw Failure(description: "Applied a stale launch snapshot to a replacement directory: \(detected)")
        }
    }

    private static func run(_ scenario: Scenario) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("FirstReconnect-\(UUID())", isDirectory: true)
        let folder = root.appendingPathComponent("Downloads", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let replace = folder.appendingPathComponent("Replace.dmg")
        let moved = root.appendingPathComponent("Moved.dmg")
        try Data([1]).write(to: moved)

        let gate = SeedGate()
        var detected: [String] = []
        var seeds = 0
        var changes = 0
        var writeError: Error?
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            readInitialEntry: gate.read,
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { changes += 1 },
            onLog: { message in
                guard message.hasPrefix("Seeded") else { return }
                seeds += 1
                // No yield between establishing the baseline and these arrivals.
                do {
                    try Data([2]).write(to: replace, options: .atomic)
                    try Data([3]).write(to: folder.appendingPathComponent("Fresh.dmg"))
                    try files.moveItem(at: moved, to: folder.appendingPathComponent("Moved.dmg"))
                } catch { writeError = error }
            }
        )
        defer {
            watcher.stop()
            gate.resume()
        }
        let launching = scenario == .launch || scenario == .pauseDuringLaunch
        if !launching { watcher.start() }
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appendingPathComponent("Existing.dmg"))
        try Data([1]).write(to: replace)
        if launching {
            watcher.start(preparingInBackground: true)
        } else if scenario != .timer {
            watcher.reconcileAfterWake()
        }

        try await wait("Missing first \(scenario) read") { gate.started }
        guard !gate.timedOut, seeds == 0, changes == 0 else {
            throw Failure(description: "The first \(scenario) read blocked the main actor or published a partial seed")
        }
        switch scenario {
        case .launch, .wake, .timer:
            for _ in 0..<5 { watcher.reconcileAfterWake() }
        case .pauseDuringLaunch:
            watcher.stop()
            gate.resume()
            watcher.reconcileAfterWake()
            try Data([5]).write(to: folder.appendingPathComponent("Paused.dmg"))
            try await Task.sleep(for: .seconds(1))
            guard seeds == 0, changes == 0, detected.isEmpty else {
                throw Failure(description: "A cancelled launch reactivated the paused watcher")
            }
            return
        case .restart:
            watcher.stop()
            watcher.reconcileAfterWake()
            try Data([4]).write(to: folder.appendingPathComponent("Paused.dmg"))
            watcher.start()
            guard seeds == 1 else { throw Failure(description: "Restart lost its synchronous boundary") }
        case .remount:
            try files.moveItem(at: folder, to: root.appendingPathComponent("Offline"))
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([5]).write(to: folder.appendingPathComponent("Different existing.dmg"))
            try Data([5]).write(to: replace)
        }
        gate.resume()
        try await wait("Lost the immediate \(scenario) arrivals") { detected.count >= 3 || writeError != nil }
        if let writeError { throw writeError }
        try Data([6]).write(to: folder.appendingPathComponent("Later.dmg"))
        try await wait("The \(scenario) event source stopped responding") { detected.contains("Later.dmg") }
        guard seeds == 1, !gate.timedOut, changes > 0,
              detected.sorted() == ["Fresh.dmg", "Later.dmg", "Moved.dmg", "Replace.dmg"] else {
            throw Failure(description: "The \(scenario) reconnect prompted for old files or delivered duplicates: \(detected)")
        }
    }

    private static func wait(_ message: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while !ready() {
            guard .now < deadline else { throw Failure(description: message) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

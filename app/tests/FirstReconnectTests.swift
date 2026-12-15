import Foundation
import Synchronization

/// Hold the first metadata read until the main actor releases it. A synchronous
/// reconnect would hit the timeout before the main actor could run anything.
private nonisolated final class SeedGate: Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let state = Mutex((started: false, timedOut: false))
    var started: Bool { state.withLock { $0.started } }
    var timedOut: Bool { state.withLock { $0.timedOut } }

    func holdFirstRead() {
        let first = state.withLock {
            let first = !$0.started
            $0.started = true
            return first
        }
        if first, release.wait(timeout: .now() + 4) == .timedOut {
            state.withLock { $0.timedOut = true }
        }
    }

    func resume() {
        release.signal()
    }
}

@main
struct FirstReconnectTests {
    private enum Scenario: String {
        case launch, pauseDuringLaunch, pauseDuringScan, arrivalDuringScan, wake, timer, restart, remount
    }
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do {
            async let launch: Void = run(.launch)
            async let pause: Void = run(.pauseDuringLaunch)
            async let pauseScan: Void = run(.pauseDuringScan)
            async let arrival: Void = run(.arrivalDuringScan)
            async let wake: Void = run(.wake)
            async let timer: Void = run(.timer)
            async let restart: Void = run(.restart)
            async let remount: Void = run(.remount)
            async let retarget: Void = retargetDuringRegistration(duringScan: false)
            async let midScan: Void = retargetDuringRegistration(duringScan: true)
            async let manual: Void = retargetDuringRegistration(duringScan: true, background: false)
            _ = try await (launch, pause, pauseScan, arrival, wake, timer, restart, remount, retarget, midScan, manual)
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func retargetDuringRegistration(duringScan: Bool, background: Bool = true) async throws {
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
            try Data([1]).write(to: downloads.appendingPathComponent("Existing.dmg"))
        }
        try files.createSymbolicLink(at: link, withDestinationURL: first)
        let switched = Mutex(false)
        let retarget: @Sendable () throws -> Void = {
            try switched.withLock { done in
                guard !done else { return }
                // Neither Downloads directory emits a rename event.
                try FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
                done = true
            }
        }
        var seeds = 0
        var seedsAtFirstRefresh: Int?
        var errorDuringSwap: Error?
        var detected = [String]()
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            readEntry: { url in
                // The listing already contains Existing.dmg. Read its namesake
                // from the other directory during the first registration scan.
                if duringScan { try retarget() }
                return try InstallerFileSnapshot.readIfPresent(at: url)
            },
            onDetected: { url, _ in detected.append(url.lastPathComponent) },
            onChanged: { if seedsAtFirstRefresh == nil { seedsAtFirstRefresh = seeds } },
            onLog: { message in
                guard message.hasPrefix("Seeded") else { return }
                seeds += 1
                guard !duringScan else { return }
                // Swap the parent before the registration handler runs.
                do { try retarget() } catch { errorDuringSwap = error }
            }
        )
        watcher.start(preparingInBackground: background)
        defer { watcher.stop() }
        try await wait("Never connected to the replacement folder") {
            (seedsAtFirstRefresh != nil && switched.withLock { $0 }) || errorDuringSwap != nil
        }
        if let errorDuringSwap { throw errorDuringSwap }
        guard seedsAtFirstRefresh == 2 else {
            throw Failure(description: "Published a stale registration before validating the folder (during scan: \(duringScan))")
        }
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
        let holdScan = scenario == .pauseDuringScan || scenario == .arrivalDuringScan
        var detected: [String] = []
        var seeds = 0
        var changes = 0
        var writeError: Error?
        let watcher = DownloadsWatcher(
            downloadsURL: folder,
            readEntry: { url in
                if holdScan { gate.holdFirstRead() }
                return try InstallerFileSnapshot.readIfPresent(at: url)
            },
            readInitialEntry: { name, directory in
                let file = try InstallerFileSnapshot.readIfPresent(name, relativeTo: directory)
                if !holdScan { gate.holdFirstRead() }
                return file
            },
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
        let launching = scenario == .launch || scenario == .pauseDuringLaunch || holdScan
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
        let expectedSeeds = holdScan ? 1 : 0
        guard !gate.timedOut, seeds == expectedSeeds, changes == 0 else {
            throw Failure(description: "The first \(scenario) read blocked the main actor or published a partial seed")
        }
        var arrivals = ["Fresh.dmg", "Moved.dmg", "Replace.dmg"]
        switch scenario {
        case .launch, .wake, .timer:
            for _ in 0..<5 { watcher.reconcileAfterWake() }
        case .arrivalDuringScan:
            // The listing has already completed. Keep events from the registration scan.
            try Data([7]).write(to: folder.appendingPathComponent("During scan.dmg"))
            arrivals.append("During scan.dmg")
        case .pauseDuringLaunch, .pauseDuringScan:
            watcher.stop()
            gate.resume()
            watcher.reconcileAfterWake()
            try Data([5]).write(to: folder.appendingPathComponent("Paused.dmg"))
            try await Task.sleep(for: .seconds(1))
            guard seeds == expectedSeeds, changes == 0, detected.isEmpty else {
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
        try await wait("Lost the immediate \(scenario) arrivals") { detected.count >= arrivals.count || writeError != nil }
        if let writeError { throw writeError }
        try Data([6]).write(to: folder.appendingPathComponent("Later.dmg"))
        try await wait("The \(scenario) event source stopped responding") { detected.contains("Later.dmg") }
        guard seeds == 1, !gate.timedOut, changes > 0,
              detected.sorted() == (arrivals + ["Later.dmg"]).sorted() else {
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

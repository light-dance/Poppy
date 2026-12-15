import Foundation
import Synchronization

private nonisolated enum Scenario: CaseIterable {
    case corruptZip, stableFailure, changesDuringAttempt, neverSettles, settles, replaced, cancelled
    case lateWake, slowFailure, slowSuccess, missing, inaccessibleThenReadable, unverifiedMount
}

private nonisolated struct Failure: Error, CustomStringConvertible {
    let description: String
}

// Advance the retry window deterministically. Disk image responses and writes
// affect only the inert fixture. No hdiutil process is started.
private nonisolated final class RetryFixture: Clock, Sendable {
    typealias Instant = ContinuousClock.Instant

    private struct State {
        var now = Instant.now
        var sleeps = 0
        var attempts = 0
    }

    private let state = Mutex(State())
    let scenario: Scenario
    let file: URL
    let volume: URL
    var minimumResolution: Duration { .nanoseconds(1) }
    var now: Instant { state.withLock { $0.now } }
    var sleeps: Int { state.withLock { $0.sleeps } }
    var attempts: Int { state.withLock { $0.attempts } }

    init(_ scenario: Scenario, file: URL, volume: URL) {
        self.scenario = scenario
        self.file = file
        self.volume = volume
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        let count = state.withLock { value in
            value.now = deadline
            value.sleeps += 1
            return value.sleeps
        }
        guard count <= 60 else { throw Failure(description: "Unbounded retry polling") }
        switch scenario {
        case .neverSettles, .settles:
            if scenario == .neverSettles || count <= 7 {
                try Data(repeating: 1, count: count + 1).write(to: file)
            }
        case .replaced:
            try Data("replacement".utf8).write(to: file, options: .atomic)
        case .missing:
            try FileManager.default.removeItem(at: file)
        case .inaccessibleThenReadable:
            try FileManager.default.setAttributes(
                [.posixPermissions: count == 1 ? 0o000 : 0o700],
                ofItemAtPath: file.deletingLastPathComponent().path
            )
        case .cancelled:
            // The test calls the same cancel method used by the notification.
            try await Task.sleep(for: .seconds(10))
        case .lateWake:
            state.withLock { $0.now = deadline.advanced(by: .seconds(60)) }
        default:
            break
        }
    }

    func run(_ arguments: [String], timeout: Duration) throws -> ShellResult {
        guard let command = arguments.first else { throw Failure(description: "Missing image command") }
        if command == "detach" {
            guard let path = arguments.last, path.hasPrefix(volume.deletingLastPathComponent().path + "/Poppy-Mount-"),
                  URL(fileURLWithPath: path).lastPathComponent == "Fixture" else {
                throw Failure(description: "Tried to detach an external volume")
            }
            try FileManager.default.moveItem(at: URL(fileURLWithPath: path), to: volume)
            return ShellResult(status: 0, output: "", error: "")
        }
        if command == "attach", [.settles, .inaccessibleThenReadable].contains(scenario) {
            return try mountFixture(arguments)
        }
        if command == "attach", scenario == .unverifiedMount {
            return try plist(["system-entities": [["mount-point": volume.path]]])
        }
        if command == "info", [.slowFailure, .slowSuccess].contains(scenario) {
            return try plist(["images": []])
        }
        let attempt = state.withLock { value in
            value.attempts += 1
            return value.attempts
        }
        let entities = [["mount-point": volume.path]]
        if command == "attach", [.slowFailure, .slowSuccess].contains(scenario) {
            guard timeout == .seconds(300) else { throw Failure(description: "Shortened the attach timeout") }
            state.withLock { $0.now = $0.now.advanced(by: .seconds(299)) }
            if scenario == .slowSuccess { return try mountFixture(arguments) }
            return ShellResult(status: 1, output: "", error: "slow image failure")
        }
        guard command == "info" else { throw Failure(description: "Unexpected image command") }
        if scenario == .changesDuringAttempt {
            try Data(repeating: 1, count: attempt + 1).write(to: file)
        } else if scenario == .unverifiedMount || ([.settles, .inaccessibleThenReadable].contains(scenario) && attempt > 1) {
            return try plist(["images": [["image-path": file.path, "system-entities": entities]]])
        }
        throw InstallServiceError.attachFailed("synthetic failure \(attempt)")
    }

    private func mountFixture(_ arguments: [String]) throws -> ShellResult {
        guard let index = arguments.firstIndex(of: "-mountrandom"), index + 1 < arguments.count,
              arguments[index + 1].hasPrefix(volume.deletingLastPathComponent().path + "/Poppy-Mount-") else {
            throw Failure(description: "Missing private mount folder")
        }
        let mount = URL(fileURLWithPath: arguments[index + 1]).appendingPathComponent("Fixture")
        try FileManager.default.moveItem(at: volume, to: mount)
        return try plist(["system-entities": [["mount-point": mount.path]]])
    }

    private func plist(_ info: [String: Any]) throws -> ShellResult {
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        return ShellResult(status: 0, output: String(decoding: data, as: UTF8.self), error: "")
    }
}

@main
struct InstallRetryTests {
    static func main() async {
        do {
            for scenario in Scenario.allCases { try await test(scenario) }
        } catch {
            print(error)
            exit(1)
        }
    }

    private static func test(_ scenario: Scenario) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("PoppyRetry-\(UUID())", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let destination = root.appendingPathComponent("Install", isDirectory: true)
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: downloads.path)
            try? files.removeItem(at: root)
        }
        let file = downloads.appendingPathComponent(scenario == .corruptZip ? "Sample.zip" : "Sample.dmg")
        try Data([1]).write(to: file)
        let volume = root.appendingPathComponent("Volume", isDirectory: true)
        if [.slowSuccess, .settles, .inaccessibleThenReadable, .unverifiedMount].contains(scenario) {
            let contents = volume.appendingPathComponent("Sample.app/Contents", isDirectory: true)
            let executable = contents.appendingPathComponent("MacOS/Sample")
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("inert".utf8).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let info = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "Sample"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        let fixture = RetryFixture(scenario, file: file, volume: volume)
        let images = DiskImageService(temporaryDirectory: root) { try fixture.run($0, timeout: $1) }
        let suite = "PoppyRetryTests.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(downloads.path, forKey: "watchedFolderPath")
        defaults.set(destination.path, forKey: "installFolderPath")
        defaults.set(false, forKey: DeleteAfterInstall.storageKey)
        let store = InstallStore(
            defaults: defaults, modelContext: nil, installer: InstallService(diskImages: images, runningAppURLs: { [] }),
            readinessClock: fixture
        )
        defer { _ = store.cancelForTermination() }
        store.handleDetectedInstallable(file, inspected: InstallerFileSnapshot.read(at: file))
        store.approveCurrentInstall()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        if scenario == .cancelled {
            while fixture.sleeps == 0, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            store.cancelCurrentInstall()
        }
        while store.records.isEmpty, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let expected: InstallRecord.Result
        let correct: Bool
        let detail = store.records.first?.detail ?? ""
        switch scenario {
        case .corruptZip:
            expected = .failed
            correct = fixture.sleeps == 5 && detail.contains("ZIP archive")
        case .stableFailure, .changesDuringAttempt:
            expected = .failed
            correct = fixture.attempts == 6 && fixture.sleeps == 5 && detail.contains("synthetic failure 6")
        case .neverSettles:
            expected = .failed
            correct = fixture.attempts == 1 && (7...60).contains(fixture.sleeps) && detail.contains("synthetic failure 1")
        case .settles:
            expected = .success
            correct = fixture.attempts == 2 && fixture.sleeps == 8
        case .cancelled:
            expected = .cancelled
            correct = fixture.attempts == 1 && fixture.sleeps == 1
        case .replaced, .missing:
            expected = .failed
            correct = fixture.attempts == 1 && fixture.sleeps == 1 && detail.contains("changed or moved")
        case .inaccessibleThenReadable:
            expected = .success
            correct = fixture.attempts == 2 && fixture.sleeps == 3
        case .lateWake:
            expected = .failed
            correct = fixture.attempts == 1 && fixture.sleeps == 1 && detail.contains("synthetic failure 1")
        case .slowFailure:
            expected = .failed
            correct = fixture.attempts == 1 && fixture.sleeps == 0 && detail.contains("slow image failure")
        case .slowSuccess:
            expected = .success
            correct = fixture.attempts == 1 && fixture.sleeps == 0
        case .unverifiedMount:
            expected = .failed
            correct = fixture.attempts == 1 && fixture.sleeps == 0 && detail.contains("private mount")
                && files.fileExists(atPath: volume.path)
        }
        guard correct, store.records.count == 1, store.records.first?.result == expected,
              files.fileExists(atPath: file.path) == (scenario != .missing) else {
            throw Failure(description: "\(scenario) had \(fixture.attempts) attempts, \(fixture.sleeps) waits, \(detail)")
        }
        if [.neverSettles, .slowFailure, .lateWake].contains(scenario) {
            guard store.diagnosticLogEntries.contains(where: { $0.message.contains("retry window expired") }) else {
                throw Failure(description: "Did not report the expired retry window for \(scenario)")
            }
        }
    }
}

import Darwin
import Foundation

@main
struct ShellTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async throws {
        // Reuse this executable for predictable output and cancellable long-running commands.
        if CommandLine.arguments.count > 1 {
            try await runFixture()
            return
        }

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("PoppyShell-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        // A deadlock in the pipe readers must fail CI instead of hanging the whole build.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            try? files.removeItem(at: root)
            print("Timed out waiting for shell processes")
            exit(1)
        }
        defer { watchdog.cancel() }

        try await testManyCommands()
        try await testPipes()
        try await testInheritedPipes(in: root)
        try await testTimeout(in: root)
        try await testProcessGroup(in: root)
        try await testInput(in: root)
        try await testCancellation(in: root)
    }

    private static func runFixture() async throws {
        switch CommandLine.arguments[1] {
        case "pipes":
            // Both pipes exceed their capacity. Keep valid text around invalid UTF-8.
            let bytes = Data(repeating: 65, count: 256 * 1024) + Data([0xff, 66])
            let stderr = Task.detached { try FileHandle.standardError.write(contentsOf: bytes) }
            try FileHandle.standardOutput.write(contentsOf: bytes)
            try await stderr.value
            exit(17)
        case "hold", "ignore-term", "closed":
            if CommandLine.arguments[1] != "hold" { signal(SIGTERM, SIG_IGN) }
            if CommandLine.arguments[1] == "closed" {
                try FileHandle.standardOutput.close()
                try FileHandle.standardError.close()
            }
            let marker = URL(fileURLWithPath: CommandLine.arguments[2])
            try Data(String(getpid()).utf8).write(to: marker, options: .atomic)
            try await Task.sleep(for: .seconds(10))
        case "grouped", "independent":
            if CommandLine.arguments[1] == "independent" {
                guard setsid() > 0 else { throw Failure(description: "Could not detach test helper") }
            } else {
                signal(SIGTERM, SIG_IGN)
            }
            let marker = URL(fileURLWithPath: CommandLine.arguments[2])
            try Data(String(getpid()).utf8).write(to: marker, options: .atomic)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !FileManager.default.fileExists(atPath: CommandLine.arguments[3]), .now < deadline {
                guard FileManager.default.fileExists(atPath: marker.path) else { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try Data().write(to: marker.appendingPathExtension("done"))
        case "inherit":
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            helper.arguments = ["helper", CommandLine.arguments[2]]
            helper.standardOutput = FileHandle.standardOutput
            helper.standardError = FileHandle.standardError
            try helper.run()
            try FileHandle.standardOutput.write(contentsOf: Data("done".utf8))
            try FileHandle.standardError.write(contentsOf: Data("last message".utf8))
        case "helper":
            let marker = URL(fileURLWithPath: CommandLine.arguments[2])
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !FileManager.default.fileExists(atPath: marker.path) && .now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try Data().write(to: marker.appendingPathExtension("done"))
        case "excessive":
            let chunk = Data(repeating: 65, count: 256 * 1024)
            for _ in 0...(Shell.maxBytesPerStream / chunk.count) {
                try FileHandle.standardOutput.write(contentsOf: chunk)
            }
        default:
            throw Failure(description: "Unknown test fixture")
        }
    }

    private static func testManyCommands() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<96 {
                group.addTask {
                    let result = try await Shell.run("/usr/bin/true", arguments: [])
                    guard result.status == 0 else { throw Failure(description: "Command failed in burst") }
                }
            }
            try await group.waitForAll()
        }
    }

    private static func testPipes() async throws {
        let result = try await Shell.run(CommandLine.arguments[0], arguments: ["pipes"])
        let expected = String(repeating: "A", count: 256 * 1024) + "\u{fffd}B"
        guard result.status == 17, result.output == expected, result.error == expected else {
            throw Failure(description: "Lost stdout, stderr, exit status or text around malformed UTF-8")
        }
        do {
            _ = try await Shell.run(CommandLine.arguments[0], arguments: ["excessive"])
            throw Failure(description: "Accepted unbounded output")
        } catch Shell.Failure.excessiveOutput {}
    }

    private static func testInheritedPipes(in root: URL) async throws {
        // The helper holds both pipes open until its parent's output has been returned.
        let marker = root.appendingPathComponent("release")
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        let result = try await Shell.run(CommandLine.arguments[0], arguments: ["inherit", marker.path])
        try Data().write(to: marker)
        guard .now < deadline, result.status == 0, result.output == "done", result.error == "last message" else {
            throw Failure(description: "Waited for inherited writers or lost final output")
        }
        while !FileManager.default.fileExists(atPath: marker.appendingPathExtension("done").path) {
            guard .now < deadline else { throw Failure(description: "Helper did not exit") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func testTimeout(in root: URL) async throws {
        let marker = root.appendingPathComponent("timed-out")
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        do {
            _ = try await Shell.run(
                CommandLine.arguments[0], arguments: ["closed", marker.path], timeout: .seconds(1)
            )
            throw Failure(description: "A stuck process did not time out")
        } catch Shell.Failure.timedOut {}
        guard .now < deadline, FileManager.default.fileExists(atPath: marker.path) else {
            throw Failure(description: "Timeout did not stop a running command")
        }
        try await expectExit(of: fixturePID(at: marker))
    }

    private static func fixturePID(at marker: URL) async throws -> pid_t {
        // An atomic write may briefly expose an empty placeholder. Wait for
        // the child's actual PID instead of just observing the filename.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while .now < deadline {
            if let text = try? String(contentsOf: marker, encoding: .utf8), let pid = pid_t(text), pid > 1 {
                return pid
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure(description: "Missing fixture PID")
    }

    private static func expectExit(of pid: pid_t) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while kill(pid, 0) == 0 || errno != ESRCH {
            guard .now < deadline else { throw Failure(description: "Fixture process remained alive") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func testProcessGroup(in root: URL) async throws {
        let grouped = root.appendingPathComponent("grouped")
        let independent = root.appendingPathComponent("independent")
        let release = root.appendingPathComponent("release-group")
        // The shell exits on SIGTERM. One child ignores it and another starts a
        // separate session, like system services that outlive the caller.
        let script = #""$1" grouped "$2" "$4" & "$1" independent "$3" "$4" & wait"#
        let tool = Task {
            try await Shell.run("/bin/sh", arguments: [
                "-c", script, "fixture", CommandLine.arguments[0], grouped.path, independent.path, release.path
            ])
        }
        defer {
            tool.cancel()
            try? Data().write(to: release)
        }
        let owned = try await fixturePID(at: grouped)
        let detached = try await fixturePID(at: independent)
        let group = getpgid(owned)
        guard group > 1, group != getpgrp(), getpgid(detached) == detached else {
            throw Failure(description: "Command did not isolate its process group")
        }
        tool.cancel()
        try await expectCancellation(tool)
        try await expectExit(of: owned)
        guard kill(detached, 0) == 0 else { throw Failure(description: "Stopped a detached helper") }
        try Data().write(to: release)
        try await expectExit(of: detached)
        guard FileManager.default.fileExists(atPath: independent.appendingPathExtension("done").path) else {
            throw Failure(description: "Detached helper never acknowledged release")
        }
    }

    private static func testInput(in root: URL) async throws {
        let input = root.appendingPathComponent("[literal].zip")
        let link = root.appendingPathComponent("link.zip")
        let fifo = root.appendingPathComponent("fifo.zip")
        try Data("input".utf8).write(to: input)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: input)
        guard mkfifo(fifo.path, 0o600) == 0 else { throw Failure(description: "Could not create test FIFO") }

        let empty = try await Shell.run("/bin/cat", arguments: [])
        let literal = try await Shell.run("/bin/cat", arguments: [], standardInputURL: input)
        guard empty.output.isEmpty, literal.output == "input" else {
            throw Failure(description: "Expected null stdin by default or the requested literal file")
        }

        for invalid in [link, fifo, root] {
            do {
                _ = try await Shell.run("/bin/cat", arguments: [], standardInputURL: invalid)
                throw Failure(description: "Accepted a symlink or non-regular input")
            } catch is POSIXError {}
        }
    }

    private static func testCancellation(in root: URL) async throws {
        let files = FileManager.default
        let markers = (0..<Shell.maxConcurrentProcesses).map { root.appendingPathComponent("running-\($0)") }
        let running = markers.enumerated().map { index, marker in
            Task {
                try await Shell.run(CommandLine.arguments[0], arguments: [index == 0 ? "ignore-term" : "hold", marker.path])
            }
        }
        defer { running.forEach { $0.cancel() } }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !markers.allSatisfy({ files.fileExists(atPath: $0.path) }) {
            guard .now < deadline else { throw Failure(description: "Could not fill all process slots") }
            try await Task.sleep(for: .milliseconds(20))
        }

        let marker = root.appendingPathComponent("must-not-run")
        // Only the reserved image queue may start while all ordinary workers are busy.
        let cleanup = try await Shell.run("/usr/bin/true", arguments: [], timeout: .seconds(2), queue: .diskImage)
        guard cleanup.status == 0 else { throw Failure(description: "ZIP work blocked disk image cleanup") }
        do {
            _ = try await Shell.run("/usr/bin/touch", arguments: [marker.path], timeout: .milliseconds(100))
            throw Failure(description: "Queued process did not time out")
        } catch Shell.Failure.timedOut {}
        let pending = Task { try await Shell.run("/usr/bin/touch", arguments: [marker.path]) }
        try await Task.sleep(for: .milliseconds(100))
        let cancellationDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        pending.cancel()
        try await expectCancellation(pending)
        guard .now < cancellationDeadline else { throw Failure(description: "Pending cancellation waited for a free slot") }

        running.forEach { $0.cancel() }
        for task in running {
            try await expectCancellation(task)
        }
        guard .now < cancellationDeadline else { throw Failure(description: "Running commands were not terminated") }
        let cancelled = Task { try await Shell.run("/usr/bin/touch", arguments: [marker.path]) }
        cancelled.cancel()
        try await expectCancellation(cancelled)

        let result = try await Shell.run("/usr/bin/true", arguments: [])
        guard result.status == 0, !files.fileExists(atPath: marker.path) else {
            throw Failure(description: "A cancelled command ran or blocked future commands")
        }
    }

    private static func expectCancellation(_ task: Task<ShellResult, any Error>) async throws {
        do {
            _ = try await task.value
            throw Failure(description: "Expected CancellationError")
        } catch is CancellationError {}
    }
}

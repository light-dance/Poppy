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
        case "hold":
            try Data().write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
            try await Task.sleep(for: .seconds(10))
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
        let running = markers.map { marker in
            Task { try await Shell.run(CommandLine.arguments[0], arguments: ["hold", marker.path]) }
        }
        defer { running.forEach { $0.cancel() } }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !markers.allSatisfy({ files.fileExists(atPath: $0.path) }) {
            guard .now < deadline else { throw Failure(description: "Could not fill all process slots") }
            try await Task.sleep(for: .milliseconds(20))
        }

        let marker = root.appendingPathComponent("must-not-run")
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

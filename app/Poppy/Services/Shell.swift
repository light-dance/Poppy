import Darwin
import Foundation

nonisolated struct ShellResult: Sendable {
    let status: Int32
    let output: String
    let error: String
}

nonisolated enum Shell {
    enum Queue: Sendable {
        case standard
        case diskImage
    }

    enum Failure: LocalizedError {
        case timedOut(String)
        case excessiveOutput(String)

        var errorDescription: String? {
            switch self {
            case .timedOut(let tool): "\(tool) timed out. Try again."
            case .excessiveOutput(let tool): "\(tool) produced too much output."
            }
        }
    }

    static let maxConcurrentProcesses = 4
    // Tools only return listings and diagnostics. A runaway writer can exhaust
    // memory well before its deadline, even with a bounded number of processes.
    static let maxBytesPerStream = 32 * 1024 * 1024

    // A batch of slow ZIP inspections must not consume the time available to
    // release an image. The installer only mounts one disk image at a time.
    private static let processes = makeQueue(named: "Poppy.Shell", limit: maxConcurrentProcesses)
    private static let imageProcesses = makeQueue(named: "Poppy.Shell.DiskImage", limit: 1)

    private static func makeQueue(named name: String, limit: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = name
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = limit
        return queue
    }

    /// The deadline includes queueing. Cancelling skips a queued launch or stops a running command.
    static func run(
        _ executable: String,
        arguments: [String],
        standardInputURL: URL? = nil,
        timeout: Duration = .seconds(120),
        queue: Queue = .standard
    ) async throws -> ShellResult {
        try Task.checkCancellation()
        let process = ShellProcess(executable: executable, arguments: arguments, standardInputURL: standardInputURL)
        let timeoutError = Failure.timedOut(URL(fileURLWithPath: executable).lastPathComponent)
        guard timeout > .zero else { throw timeoutError }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            process.stop(with: timeoutError)
        }
        defer { timer.cancel() }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.schedule(on: queue == .diskImage ? imageProcesses : processes, continuation: continuation)
            }
        } onCancel: {
            process.stop(with: CancellationError())
        }
        try Task.checkCancellation()
        return result
    }
}

private nonisolated final class ShellProcess: @unchecked Sendable {
    private let executable: String
    private let arguments: [String]
    private let standardInputURL: URL?
    private let lock = NSLock()
    private var pending: CheckedContinuation<ShellResult, any Error>?
    private var interruption: (any Error)?

    init(executable: String, arguments: [String], standardInputURL: URL?) {
        self.executable = executable
        self.arguments = arguments
        self.standardInputURL = standardInputURL
    }

    func schedule(on queue: OperationQueue, continuation: CheckedContinuation<ShellResult, any Error>) {
        let failure = lock.withLock {
            if interruption == nil { pending = continuation }
            return interruption
        }
        if let failure {
            continuation.resume(throwing: failure)
            return
        }

        queue.addOperation {
            // Either this operation or cancellation takes ownership of the continuation.
            guard let continuation = self.lock.withLock({ self.takePending() }) else { return }
            continuation.resume(with: Result { try self.runToCompletion() })
        }
    }

    // Called with the lock held.
    private func takePending() -> CheckedContinuation<ShellResult, any Error>? {
        defer { pending = nil }
        return pending
    }

    func stop(with error: any Error) {
        let queued = lock.withLock {
            if interruption == nil { interruption = error }
            return takePending()
        }
        queued?.resume(throwing: error)
    }

    private func runToCompletion() throws -> ShellResult {
        let input = try standardInputURL.map(openInput)
        defer { try? input?.close() }
        let pipes = [Pipe(), Pipe()]
        let readers = pipes.map(\.fileHandleForReading)
        var descriptors = readers.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var data = [Data(), Data()]

        let pid = try launch(input: input, output: pipes[0], error: pipes[1])
        var status: Int32 = 0
        var reaped = false
        defer { if !reaped { stopChild(pid) } }
        for pipe in pipes { try pipe.fileHandleForWriting.close() }

        // A helper can inherit either pipe and hold it open after the tool exits. Poll
        // both together and only drain bytes already buffered once the child is gone.
        while !reaped {
            if let interruption = lock.withLock({ interruption }) { throw interruption }
            let state = waitpid(pid, &status, WNOHANG)
            if state < 0 {
                if errno == EINTR { continue }
                reaped = errno == ECHILD
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            reaped = state == pid
            if !reaped {
                let ready = poll(&descriptors, 2, 25)
                if ready < 0 && errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if ready <= 0 { continue }
            }
            for index in readers.indices {
                let descriptor = descriptors[index]
                guard descriptor.fd >= 0, reaped || descriptor.revents != 0 else { continue }
                try drainBufferedBytes(from: readers[index], into: &data[index])
                if descriptor.revents & Int16(POLLHUP) != 0 { descriptors[index].fd = -1 }
            }
        }

        // Match Process.terminationStatus for both ordinary exits and terminating signals.
        if let interruption = lock.withLock({ interruption }) { throw interruption }
        let signal = status & 0x7f
        return ShellResult(
            status: signal == 0 ? (status >> 8) & 0xff : signal,
            output: String(decoding: data[0], as: UTF8.self),
            error: String(decoding: data[1], as: UTF8.self)
        )
    }

    private func drainBufferedBytes(from reader: FileHandle, into data: inout Data) throws {
        // On Darwin, st_size on a pipe is its current buffered byte count.
        var info = stat()
        guard fstat(reader.fileDescriptor, &info) == 0 else { throw POSIXError(.EIO) }
        var remaining = Int(info.st_size)
        guard remaining <= Shell.maxBytesPerStream - data.count else {
            throw Shell.Failure.excessiveOutput(URL(fileURLWithPath: executable).lastPathComponent)
        }
        while remaining > 0 {
            guard let bytes = try reader.read(upToCount: remaining), !bytes.isEmpty else { throw POSIXError(.EIO) }
            data.append(bytes)
            remaining -= bytes.count
        }
    }

    // Keep the leader unreaped until the last signal so its group ID cannot
    // be recycled if it exits before a helper that ignores SIGTERM.
    private func stopChild(_ pid: pid_t) {
        guard pid > 1 else { return }
        let target = pid == getpgrp() ? pid : -pid
        _ = kill(target, SIGTERM)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        while .now < deadline, kill(target, 0) == 0 {
            usleep(10_000)
        }
        _ = kill(target, SIGKILL)
        // The direct child could have changed groups. It is still ours to reap.
        _ = kill(pid, SIGKILL)
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
    }

    private func launch(input: FileHandle?, output: Pipe, error: Pipe) throws -> pid_t {
        func check(_ status: Int32) throws {
            if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        }

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let input {
            try check(posix_spawn_file_actions_adddup2(&actions, input.fileDescriptor, STDIN_FILENO))
        } else {
            // Never let an interactive prompt stall an unattended install.
            try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        }
        try check(posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, error.fileHandleForWriting.fileDescriptor, STDERR_FILENO))
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        var mask = sigset_t()
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        // Group zero here gives the tool its own group, named for its PID.
        // Helpers that detach into another group or session remain independent.
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        var argv = ([executable] + arguments).map { strdup($0) }
        defer { for value in argv { free(value) } }
        guard !argv.contains(nil) else { throw POSIXError(.ENOMEM) }
        argv.append(nil)
        var pid: pid_t = 0
        if let interruption = lock.withLock({ interruption }) { throw interruption }
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, environ))
        return pid
    }

    private func openInput(_ url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        // The download may have been replaced by a link or FIFO while waiting for a slot.
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw POSIXError(.EINVAL)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}

import Darwin
import Foundation

nonisolated struct ShellResult: Sendable {
    let status: Int32
    let output: String
    let error: String
}

nonisolated enum Shell {
    static let maxConcurrentProcesses = 4

    // Each process needs a worker to drain each pipe. Queue pending operations without
    // occupying workers, or a large batch of ZIPs can starve its own stderr readers.
    private static let processes: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Poppy.Shell"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = maxConcurrentProcesses
        return queue
    }()

    /// Runs a command off the main actor. Cancelling the task skips a queued launch or terminates a running one.
    static func run(_ executable: String, arguments: [String], standardInputURL: URL? = nil) async throws -> ShellResult {
        let process = ShellProcess(executable: executable, arguments: arguments, standardInputURL: standardInputURL)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.schedule(on: processes, continuation: continuation)
            }
        } onCancel: {
            process.terminate()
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
    private var isCancelled = false
    private var runningProcess: Process?
    private var errorData = Data()

    init(executable: String, arguments: [String], standardInputURL: URL?) {
        self.executable = executable
        self.arguments = arguments
        self.standardInputURL = standardInputURL
    }

    func schedule(on queue: OperationQueue, continuation: CheckedContinuation<ShellResult, any Error>) {
        let scheduled = lock.withLock {
            guard !isCancelled else { return false }
            pending = continuation
            return true
        }
        guard scheduled else {
            continuation.resume(throwing: CancellationError())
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

    private func runToCompletion() throws -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        // Never let a tool (e.g. hdiutil license prompts) block waiting on interactive input.
        let input = try standardInputURL.map(openInput)
        defer { try? input?.close() }
        process.standardInput = input ?? FileHandle.nullDevice

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try lock.withLock {
            guard !isCancelled else { throw CancellationError() }
            try process.run()
            runningProcess = process
        }

        // Drain both pipes concurrently so neither fills up and blocks the process.
        let errorGroup = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: errorGroup) {
            self.errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        }
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        errorGroup.wait()
        process.waitUntilExit()

        let output = String(decoding: outputData, as: UTF8.self)
        let error = String(decoding: errorData, as: UTF8.self)
        return ShellResult(status: process.terminationStatus, output: output, error: error)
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

    func terminate() {
        let queued = lock.withLock {
            isCancelled = true
            if let runningProcess, runningProcess.isRunning {
                runningProcess.terminate()
            }
            return takePending()
        }
        queued?.resume(throwing: CancellationError())
    }
}

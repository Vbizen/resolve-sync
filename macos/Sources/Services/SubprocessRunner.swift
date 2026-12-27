import Foundation

/// Result returned by `SubprocessRunner` after draining stdout/stderr completely.
public struct SubprocessResult: Sendable {
    public let terminationStatus: Int32
    public let stdout: Data
    public let stderr: Data

    public var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    public var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private struct UncheckedSendableHandle: @unchecked Sendable {
    let handle: FileHandle
}

/// Deadlock-free macOS `Process` runner.
///
/// Always drains both `stdout` and `stderr` pipes concurrently on background threads
/// BEFORE calling `waitUntilExit()`, preventing the classic 64 KB POSIX pipe buffer
/// deadlock on large `.aaf` or DaVinci Resolve Studio timelines.
public enum SubprocessRunner {
    /// Runs an executable synchronously on the calling background OS thread.
    /// Never invoke directly on `@MainActor` or Swift's cooperative pool for long-running work.
    public static func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        captureStderr: Bool = true
    ) throws -> SubprocessResult {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }

        let stdoutPipe = Pipe()
        proc.standardOutput = stdoutPipe

        let stderrPipe: Pipe? = captureStderr ? Pipe() : nil
        if let stderrPipe {
            proc.standardError = stderrPipe
        } else {
            proc.standardError = FileHandle.nullDevice
        }

        try proc.run()

        // Close parent-side write ends after launch so EOF arrives cleanly on child exit
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe?.fileHandleForWriting.close()

        let stdoutBox = LockedDataBox()
        let stderrBox = LockedDataBox()
        let stdoutReader = UncheckedSendableHandle(handle: stdoutPipe.fileHandleForReading)
        let stderrReader = stderrPipe.map { UncheckedSendableHandle(handle: $0.fileHandleForReading) }
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stdoutReader.handle.readDataToEndOfFile()
            stdoutBox.set(data)
            try? stdoutReader.handle.close()
            group.leave()
        }

        if let stderrReader {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = stderrReader.handle.readDataToEndOfFile()
                stderrBox.set(data)
                try? stderrReader.handle.close()
                group.leave()
            }
        }

        group.wait()
        proc.waitUntilExit()

        return SubprocessResult(
            terminationStatus: proc.terminationStatus,
            stdout: stdoutBox.get(),
            stderr: stderrBox.get()
        )
    }

    /// Runs an executable off Swift's cooperative thread pool on a dedicated GCD worker thread.
    public static func runAsync(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        captureStderr: Bool = true
    ) async throws -> SubprocessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try run(
                        executableURL: executableURL,
                        arguments: arguments,
                        environment: environment,
                        captureStderr: captureStderr
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

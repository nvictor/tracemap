import Foundation

public struct GCXResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs the gcx executable. Tests replace this with canned responses.
public protocol GCXRunning: Sendable {
    func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> GCXResult
}

/// Finds gcx without relying on the shell. GUI apps start with a short PATH that misses Homebrew.
public enum GCXLocator {
    public static func candidates(home: String, path: String?) -> [String] {
        var directories = (path ?? "").split(separator: ":").map(String.init)
        directories += [
            "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/go/bin", "\(home)/bin", "/usr/bin",
        ]
        var seen = Set<String>()
        return directories.filter { !$0.isEmpty && seen.insert($0).inserted }.map { "\($0)/gcx" }
    }

    /// `override` is the path the user picked in Settings. When set, nothing else is tried.
    public static func locate(
        override: String?,
        home: String = NSHomeDirectory(),
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) throws -> URL {
        let chosen = (override ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosen.isEmpty {
            let expanded = (chosen as NSString).expandingTildeInPath
            guard isExecutable(expanded) else { throw GCXError.notInstalled(searched: [expanded]) }
            return URL(fileURLWithPath: expanded)
        }
        let all = candidates(home: home, path: path)
        guard let found = all.first(where: isExecutable) else { throw GCXError.notInstalled(searched: all) }
        return URL(fileURLWithPath: found)
    }
}

/// Runs gcx with `Process`: an explicit executable and an argument array, never a shell string.
public struct ProcessRunner: GCXRunning {
    /// A response larger than this is refused instead of being loaded into memory.
    public var maxOutputBytes: Int

    public init(maxOutputBytes: Int = 48 << 20) {
        self.maxOutputBytes = maxOutputBytes
    }

    public func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> GCXResult {
        let state = RunState()
        let limit = maxOutputBytes
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<GCXResult, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        with: Result { try Self.runBlocking(executable, arguments, timeout, limit, state) })
                }
            }
        } onCancel: {
            state.stop(.cancelled)
        }
    }

    static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        environment["PATH"] = [environment["PATH"], extra].compactMap { $0 }.joined(separator: ":")
        environment["NO_COLOR"] = "1"
        return environment
    }

    private static func runBlocking(
        _ executable: URL, _ arguments: [String], _ timeout: TimeInterval, _ limit: Int, _ state: RunState
    ) throws -> GCXResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment()
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        guard state.attach(process) else { throw CancellationError() }
        do {
            try process.run()
        } catch {
            throw GCXError.launchFailed(error.localizedDescription)
        }
        state.started()

        let deadline = DispatchWorkItem { state.stop(.timedOut) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)

        // Both pipes are drained at once. Reading one after the other deadlocks when the other fills up.
        let group = DispatchGroup()
        let out = Buffer()
        let err = Buffer()
        for (pipe, buffer) in [(outPipe, out), (errPipe, err)] {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                let handle = pipe.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    if !buffer.append(chunk, limit: limit) { state.stop(.overflow) }
                }
            }
        }
        process.waitUntilExit()
        group.wait()
        deadline.cancel()

        switch state.reason {
        case .cancelled: throw CancellationError()
        case .timedOut: throw GCXError.timedOut(seconds: Int(timeout))
        case .overflow: throw GCXError.outputTooLarge(megabytes: limit >> 20)
        case nil: return GCXResult(exitCode: process.terminationStatus, stdout: out.data, stderr: err.data)
        }
    }
}

private final class Buffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var data: Data { lock.withLock { storage } }

    /// False once the limit is passed. The rest of the output is dropped.
    func append(_ chunk: Data, limit: Int) -> Bool {
        lock.withLock {
            guard storage.count + chunk.count <= limit else { return false }
            storage.append(chunk)
            return true
        }
    }
}

private final class RunState: @unchecked Sendable {
    enum Reason { case cancelled, timedOut, overflow }

    private let lock = NSLock()
    private var process: Process?
    private var running = false
    private var stopped: Reason?

    var reason: Reason? { lock.withLock { stopped } }

    /// False when the task was cancelled before the process existed.
    func attach(_ process: Process) -> Bool {
        lock.withLock {
            guard stopped == nil else { return false }
            self.process = process
            return true
        }
    }

    func started() {
        lock.withLock {
            running = true
            if stopped != nil { process?.terminate() }
        }
    }

    func stop(_ reason: Reason) {
        lock.withLock {
            guard stopped == nil else { return }
            stopped = reason
            // `terminate` raises on a process that was never launched.
            if running, process?.isRunning == true { process?.terminate() }
        }
    }
}

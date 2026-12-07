import Foundation
import os

/// One allowed gcx call. Only this module can create one, so the UI cannot run arbitrary commands.
public struct GCXInvocation: Sendable, Equatable {
    /// Arguments after the executable.
    public let arguments: [String]
    /// What is safe to log: the command shape without query text or label values.
    public let summary: String
    public let timeout: TimeInterval

    init(_ arguments: [String], summary: String, timeout: TimeInterval = 30) {
        // Agent mode gives JSON errors on stdout and no color.
        self.arguments = ["--agent"] + arguments
        self.summary = summary
        self.timeout = timeout
    }
}

public struct GCXContext: Decodable, Sendable, Hashable, Identifiable {
    public let name: String
    public let current: Bool
    /// Grafana URL, when gcx reports it.
    public let server: String?

    public var id: String { name }

    public init(name: String, current: Bool = false, server: String? = nil) {
        self.name = name
        self.current = current
        self.server = server
    }

    enum CodingKeys: String, CodingKey { case name, current, server }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        current = try container.decodeIfPresent(Bool.self, forKey: .current) ?? false
        server = try container.decodeIfPresent(String.self, forKey: .server)
    }
}

public struct GCXDatasource: Decodable, Sendable, Hashable, Identifiable {
    public let uid: String
    public let name: String
    public let type: String

    public var id: String { uid }

    public init(uid: String, name: String, type: String) {
        self.uid = uid
        self.name = name
        self.type = type
    }
}

public struct Diagnostic: Sendable, Identifiable {
    public let id = UUID()
    public let date: Date
    public let command: String
    public let milliseconds: Int
    public let bytes: Int
    /// Nil on success.
    public let failure: String?
}

/// The only door to gcx. Bounds concurrency, applies timeouts, classifies failures, and keeps a redacted log.
public actor GCX {
    private let runner: GCXRunning
    private let maxConcurrent: Int
    private var executable: URL?
    private var notInstalled: GCXError = .notInstalled(searched: [])
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var log: [Diagnostic] = []
    private let logger = Logger(subsystem: "com.mellowfleet.gcx", category: "gcx")

    public init(runner: GCXRunning = ProcessRunner(), executable: URL? = nil, maxConcurrent: Int = 2) {
        self.runner = runner
        self.executable = executable
        self.maxConcurrent = max(1, maxConcurrent)
    }

    /// Finds gcx again. Call at launch and when the path in Settings changes.
    @discardableResult
    public func locate(override: String?) throws -> URL {
        do {
            let url = try GCXLocator.locate(override: override)
            executable = url
            return url
        } catch let error as GCXError {
            executable = nil
            notInstalled = error
            throw error
        }
    }

    public var diagnostics: [Diagnostic] { log }

    // MARK: Connection metadata (allowed before a scope exists)

    public func version() async throws -> String {
        let data = try await run(GCXInvocation(["--version"], summary: "--version", timeout: 10))
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func contexts() async throws -> [GCXContext] {
        struct Response: Decodable { var contexts: [GCXContext] }
        let data = try await run(GCXInvocation(["config", "list-contexts", "-o", "json"], summary: "config list-contexts", timeout: 10))
        return try Self.decode(Response.self, from: data).contexts
    }

    /// Data sources of one plugin type in one context. The global context is never changed.
    public func datasources(context: String, type: String) async throws -> [GCXDatasource] {
        struct Response: Decodable { var datasources: [GCXDatasource]? }
        let data = try await run(
            GCXInvocation(
                ["datasources", "list", "--type", type, "--context", context, "-o", "json"],
                summary: "datasources list --type \(type)"))
        return try Self.decode(Response.self, from: data).datasources ?? []
    }

    // MARK: Execution

    func run(_ invocation: GCXInvocation) async throws -> Data {
        guard let executable else { throw notInstalled }
        await acquire()
        defer { release() }
        try Task.checkCancellation()

        let started = Date()
        do {
            let result = try await runner.run(executable: executable, arguments: invocation.arguments, timeout: invocation.timeout)
            guard result.exitCode == 0 else { throw GCXError.classify(result) }
            record(invocation, started, bytes: result.stdout.count, failure: nil)
            return result.stdout
        } catch {
            if !(error is CancellationError) {
                record(invocation, started, bytes: 0, failure: (error as? LocalizedError)?.errorDescription ?? "\(error)")
            }
            throw error
        }
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            let preview = Redactor.redact(String(String(decoding: data.prefix(200), as: UTF8.self)))
            throw GCXError.malformed("Could not read the gcx response (\(type)). It starts with: \(preview)")
        }
    }

    private func record(_ invocation: GCXInvocation, _ started: Date, bytes: Int, failure: String?) {
        let entry = Diagnostic(
            date: started, command: invocation.summary,
            milliseconds: Int(Date().timeIntervalSince(started) * 1000), bytes: bytes, failure: failure)
        log.append(entry)
        if log.count > 100 { log.removeFirst(log.count - 100) }
        logger.info("gcx \(entry.command, privacy: .public) \(entry.milliseconds)ms \(entry.bytes)B \(entry.failure ?? "ok", privacy: .public)")
    }

    private func acquire() async {
        if running < maxConcurrent {
            running += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            // The slot passes straight to the next caller.
            waiters.removeFirst().resume()
        }
    }
}

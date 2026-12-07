import Foundation

public enum GCXError: Error, Equatable, Sendable {
    case notInstalled(searched: [String])
    case launchFailed(String)
    case timedOut(seconds: Int)
    case outputTooLarge(megabytes: Int)
    /// Missing, expired, or rejected credentials. Fixed with `gcx login`, never inside the app.
    case authentication(String)
    case configuration(String)
    case network(String)
    /// The backend or this gcx version does not offer the capability.
    case unavailable(String)
    case invalidQuery(String)
    case failed(exitCode: Int32, summary: String, detail: String)
    /// gcx answered, but not in the shape this app understands.
    case malformed(String)

    public var isAuthentication: Bool {
        if case .authentication = self { return true }
        return false
    }

    /// Turns a non-zero gcx exit into an error. In agent mode gcx prints one JSON error object on stdout.
    public static func classify(_ result: GCXResult) -> GCXError {
        struct Envelope: Decodable {
            struct Body: Decodable {
                var summary: String?
                var details: String?
                var suggestions: [String]?
            }
            var type: String?
            var error: Body?
        }

        var summary = ""
        var detail = ""
        let text = String(decoding: result.stdout, as: UTF8.self) + "\n" + String(decoding: result.stderr, as: UTF8.self)
        for line in text.split(separator: "\n") where line.contains("gcx.error") {
            guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(line.utf8)), let body = envelope.error
            else { continue }
            summary = body.summary ?? ""
            detail = ([body.details ?? ""] + (body.suggestions ?? [])).filter { !$0.isEmpty }.joined(separator: "\n")
            break
        }
        if summary.isEmpty {
            summary = "gcx failed"
            detail = String(String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        }
        detail = Redactor.redact(detail)

        let lowered = summary.lowercased()
        if result.exitCode == 3 || lowered.contains("authentication") || lowered.contains("authorization")
            || lowered.contains("keychain") || lowered.contains("credential")
        {
            return .authentication(detail)
        }
        if lowered.contains("invalid configuration") { return .configuration(detail) }
        if lowered.contains("network") { return .network(detail) }
        if lowered.contains("not available") || lowered.contains("unsupported") { return .unavailable(detail) }
        if lowered.contains("invalid query") { return .invalidQuery(detail) }
        return .failed(exitCode: result.exitCode, summary: summary, detail: detail)
    }
}

extension GCXError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notInstalled: "gcx was not found"
        case .launchFailed: "gcx could not be started"
        case .timedOut: "gcx timed out"
        case .outputTooLarge: "The response is too large"
        case .authentication: "Grafana rejected the gcx credentials"
        case .configuration: "The gcx context is not set up"
        case .network: "Grafana could not be reached"
        case .unavailable: "Not available on this backend"
        case .invalidQuery: "The backend rejected the query"
        case .failed(_, let summary, _): summary
        case .malformed: "gcx returned an unexpected response"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .notInstalled(let searched):
            "Install the Grafana gcx CLI, or choose its location in Settings. Looked in: \(searched.joined(separator: ", "))"
        case .launchFailed(let detail): detail
        case .timedOut(let seconds): "No answer after \(seconds) seconds. Narrow the scope or try again."
        case .outputTooLarge(let megabytes):
            "The backend returned more than \(megabytes) MB. Narrow the scope so less data matches."
        case .authentication(let detail):
            "Run `gcx login` in Terminal for this context, then try again.\n\(detail)"
        case .configuration(let detail):
            "Run `gcx login` to connect this context to a Grafana stack.\n\(detail)"
        case .network(let detail), .unavailable(let detail), .invalidQuery(let detail), .malformed(let detail): detail
        case .failed(let exitCode, _, let detail): detail.isEmpty ? "gcx exited with code \(exitCode)." : detail
        }
    }
}

/// Strips anything that looks like a credential before text is logged or shown.
public enum Redactor {
    private static let patterns: [(NSRegularExpression, String)] = [
        ("(?i)(authorization\\s*[:=]\\s*)(\\w+\\s+)?[^\\s\"',]+", "$1<redacted>"),
        ("(?i)bearer\\s+[A-Za-z0-9._~+/=-]+", "Bearer <redacted>"),
        ("gl(?:sa|c|cia)_[A-Za-z0-9_=-]+", "<redacted>"),
        ("(?i)((?:token|password|passwd|secret|api[_-]?key|cookie)\"?\\s*[:=]\\s*\"?)[^&\\s\"',}]+", "$1<redacted>"),
        ("://[^/\\s:@]+:[^/\\s@]+@", "://<redacted>@"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    public static func redact(_ text: String) -> String {
        patterns.reduce(text) { current, entry in
            entry.0.stringByReplacingMatches(
                in: current, range: NSRange(current.startIndex..., in: current), withTemplate: entry.1)
        }
    }
}

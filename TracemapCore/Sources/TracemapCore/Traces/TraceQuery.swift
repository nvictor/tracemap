import Foundation

public enum TimeWindow: Int, Codable, CaseIterable, Identifiable, Sendable {
    case five = 5, fifteen = 15, thirty = 30, hour = 60

    public var id: Int { rawValue }
    public var seconds: Double { Double(rawValue) * 60 }
    public var title: String { self == .hour ? "Last hour" : "Last \(rawValue) minutes" }
}

public enum SpanKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case server, consumer, client, producer, `internal`

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

/// What counts as a failed span. Span error status is not always an application failure, so this is a choice.
public enum ErrorRule: String, Codable, CaseIterable, Identifiable, Sendable {
    case status, http5xx

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .status: "Span status is error"
        case .http5xx: "HTTP status is 5xx"
        }
    }

    var condition: String {
        switch self {
        case .status: "status = error"
        case .http5xx: "span.http.response.status_code >= 500"
        }
    }
}

public enum TraceQueryError: Error, Equatable, LocalizedError {
    case invalidAttribute(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAttribute(let name): "\"\(name)\" is not a valid TraceQL attribute"
        }
    }

    public var recoverySuggestion: String? {
        "Fix it in Settings, under Mapping. Attributes start with resource. or span., such as resource.service.name."
    }
}

/// The fixed time range of one refresh. Rate, errors, and latency all use the same instants.
public struct TimeRange: Sendable, Equatable {
    public let start: Date
    public let end: Date

    /// Whole seconds, because that is the precision Tempo is asked with.
    public init(window: TimeWindow, now: Date) {
        end = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        start = end.addingTimeInterval(-window.seconds)
    }

    var arguments: [String] {
        let formatter = ISO8601DateFormatter()
        return ["--from", formatter.string(from: start), "--to", formatter.string(from: end)]
    }
}

public enum TraceSearch: String, CaseIterable, Identifiable, Sendable {
    case failed, slow, recent

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

/// Builds every TraceQL expression and gcx call Tracemap can make. Each one starts from a validated scope.
public enum TraceCommands {
    static func checked(_ attribute: String) throws -> String {
        guard attribute.range(of: "^(resource|span)\\.[A-Za-z_][A-Za-z0-9_.-]*$", options: .regularExpression) != nil else {
            throw TraceQueryError.invalidAttribute(attribute)
        }
        return attribute
    }

    /// The spanset filter: every scope condition, the span kinds, then anything that narrows further.
    static func filter(_ scope: ValidatedScope, _ settings: MapSettings, extra: [String] = []) -> String {
        var conditions = scope.traceQLConditions
        let kinds = settings.spanKinds.map { "kind = \($0.rawValue)" }
        if kinds.count == 1 { conditions.append(kinds[0]) }
        if kinds.count > 1 { conditions.append("(" + kinds.joined(separator: " || ") + ")") }
        return "{ " + (conditions + extra).joined(separator: " && ") + " }"
    }

    /// Conditions that pin one service inside its group. An empty group value means the attribute is absent.
    static func identity(_ service: ServiceStats, _ settings: MapSettings, operation: String? = nil) throws -> [String] {
        var conditions = ["\(try checked(settings.serviceAttribute)) = \(ValidatedScope.quote(service.name))"]
        for (attribute, value) in zip(settings.grouping, service.group) {
            conditions.append(value.isEmpty ? "\(try checked(attribute)) = nil" : "\(try checked(attribute)) = \(ValidatedScope.quote(value))")
        }
        if let operation { conditions.append("name = \(ValidatedScope.quote(operation))") }
        return conditions
    }

    public enum Aggregate: Sendable {
        case rate, errorRate, latency

        var title: String {
            switch self {
            case .rate: "rate"
            case .errorRate: "error rate"
            case .latency: "latency"
            }
        }
    }

    /// A TraceQL metrics expression. `service` nil gives the map (grouped by service), otherwise that service's operations.
    public static func metricsExpression(
        _ aggregate: Aggregate, _ scope: ValidatedScope, _ settings: MapSettings, service: ServiceStats? = nil
    ) throws -> String {
        var extra = try service.map { try identity($0, settings) } ?? []
        if aggregate == .errorRate { extra.append(settings.errorRule.condition) }
        let by = try service == nil ? ([settings.serviceAttribute] + settings.grouping).map(checked) : ["name"]
        let function =
            aggregate == .latency
            ? "quantile_over_time(duration, \(Format.trimmed(settings.quantile, digits: 3)))" : "rate()"
        return "\(filter(scope, settings, extra: extra)) | \(function) by (\(by.joined(separator: ", ")))"
    }

    public static func metrics(
        _ aggregate: Aggregate, _ scope: ValidatedScope, _ settings: MapSettings, range: TimeRange, service: ServiceStats? = nil
    ) throws -> GCXInvocation {
        GCXInvocation(
            ["traces", "metrics", "-d", scope.scope.datasourceUID, "--expr",
             try metricsExpression(aggregate, scope, settings, service: service), "--instant"]
                + range.arguments + ["--context", scope.scope.context, "-o", "json"],
            summary: "traces metrics (\(aggregate.title) by \(service == nil ? "service" : "operation"))", timeout: 90)
    }

    /// A scoped trace search for one service. Returns search results only, never whole traces.
    public static func searchExpression(
        _ search: TraceSearch, _ scope: ValidatedScope, _ settings: MapSettings, service: ServiceStats, operation: String?,
        slowerThan: Double?
    ) throws -> String {
        var extra = try identity(service, settings, operation: operation)
        switch search {
        case .failed: extra.append(settings.errorRule.condition)
        case .slow: if let slowerThan, slowerThan > 0 { extra.append("duration > \(max(1, Int(slowerThan * 1000)))ms") }
        case .recent: break
        }
        return filter(scope, settings, extra: extra)
    }

    public static func search(
        _ search: TraceSearch, _ scope: ValidatedScope, _ settings: MapSettings, range: TimeRange, service: ServiceStats,
        operation: String?, slowerThan: Double?
    ) throws -> GCXInvocation {
        GCXInvocation(
            ["traces", "query", "-d", scope.scope.datasourceUID, "--expr",
             try searchExpression(search, scope, settings, service: service, operation: operation, slowerThan: slowerThan),
             "--limit", "\(settings.traceLimit)"] + range.arguments + ["--context", scope.scope.context, "-o", "json"],
            summary: "traces query (\(search.rawValue) traces of one service, limit \(settings.traceLimit))", timeout: 60)
    }

    /// Scoped attribute names, to offer grouping choices.
    public static func labels(_ scope: ValidatedScope, _ settings: MapSettings) -> GCXInvocation {
        GCXInvocation(
            ["traces", "labels", "-d", scope.scope.datasourceUID, "--scope", "resource", "--query", filter(scope, settings),
             "--context", scope.scope.context, "-o", "json"],
            summary: "traces labels (scoped)", timeout: 30)
    }
}

/// One series of a TraceQL metrics query: its labels and its value.
public struct TraceSeries: Decodable, Sendable, Equatable {
    public let labels: [String: String]
    public let value: Double

    public init(labels: [String: String], value: Double) {
        self.labels = labels
        self.value = value
    }

    private struct Label: Decodable {
        struct Value: Decodable {
            var stringValue: String?
            var intValue: Loose?
            var doubleValue: Double?
            var boolValue: Bool?
        }
        var key: String
        var value: Value?
    }

    /// Protobuf JSON writes 64-bit integers as strings.
    private struct Loose: Decodable {
        let text: String

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                text = value
            } else {
                text = String(try container.decode(Int.self))
            }
        }
    }

    private struct Sample: Decodable { var value: Double? }

    enum CodingKeys: String, CodingKey { case labels, value, samples }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var labels: [String: String] = [:]
        for label in try container.decodeIfPresent([Label].self, forKey: .labels) ?? [] {
            let value = label.value
            labels[label.key] =
                value?.stringValue ?? value?.intValue?.text ?? value?.doubleValue.map { Format.trimmed($0, digits: 4) }
                ?? value?.boolValue.map { "\($0)" } ?? ""
        }
        self.labels = labels
        // Instant queries carry `value`. A range answer is reduced to its last sample.
        let instant = try container.decodeIfPresent(Double.self, forKey: .value)
        let samples = try container.decodeIfPresent([Sample].self, forKey: .samples)
        // A series without a value is omitted by protobuf JSON when the value is zero.
        value = instant ?? samples?.last?.value ?? 0
    }
}

public struct TraceSummary: Decodable, Sendable, Identifiable, Equatable {
    public let traceID: String
    public let rootServiceName: String?
    public let rootTraceName: String?
    public let startTimeUnixNano: String?
    public let durationMs: Double?

    public var id: String { traceID }
    public var start: Date? { startTimeUnixNano.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1_000_000_000) } }

    public init(traceID: String, rootServiceName: String?, rootTraceName: String?, startTimeUnixNano: String?, durationMs: Double?) {
        self.traceID = traceID
        self.rootServiceName = rootServiceName
        self.rootTraceName = rootTraceName
        self.startTimeUnixNano = startTimeUnixNano
        self.durationMs = durationMs
    }

    /// A Grafana Explore link for this trace. Opening it is the user's explicit choice to see the whole trace,
    /// which may include spans outside the scope. Tracemap itself never fetches it.
    public func exploreURL(server: String?, datasourceUID: String) -> URL? {
        guard let server, traceID.range(of: "^[0-9a-fA-F]{8,32}$", options: .regularExpression) != nil,
            var components = URLComponents(string: server), ["http", "https"].contains(components.scheme ?? "")
        else { return nil }
        let panes = #"{"tm":{"datasource":"\#(datasourceUID)","queries":[{"refId":"A","datasource":{"type":"tempo","uid":"\#(datasourceUID)"},"queryType":"traceql","query":"\#(traceID)"}],"range":{"from":"now-6h","to":"now"}}}"#
        components.path = (components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path) + "/explore"
        components.queryItems = [URLQueryItem(name: "schemaVersion", value: "1"), URLQueryItem(name: "panes", value: panes)]
        return components.url
    }
}

extension GCX {
    struct MetricsResponse: Decodable {
        var series: [TraceSeries]?
        var status: String?
    }

    func traceMetrics(_ invocation: GCXInvocation) async throws -> (series: [TraceSeries], partial: Bool) {
        let response = try Self.decode(MetricsResponse.self, from: try await run(invocation))
        return (response.series ?? [], (response.status ?? "").uppercased().contains("PARTIAL"))
    }

    public func traceAttributes(_ scope: ValidatedScope, _ settings: MapSettings) async throws -> [String] {
        struct Response: Decodable {
            struct Group: Decodable {
                var name: String
                var tags: [String]?
            }
            var scopes: [Group]?
        }
        let response = try Self.decode(Response.self, from: try await run(TraceCommands.labels(scope, settings)))
        return (response.scopes ?? []).flatMap { group in (group.tags ?? []).map { "\(group.name).\($0)" } }
            .filter { (try? TraceCommands.checked($0)) != nil }.sorted()
    }

    /// A bounded list of matching traces. A search limit is never a count.
    public func traces(
        _ search: TraceSearch, _ scope: ValidatedScope, _ settings: MapSettings, range: TimeRange, service: ServiceStats,
        operation: String?, slowerThan: Double?
    ) async throws -> [TraceSummary] {
        struct Response: Decodable { var traces: [TraceSummary]? }
        let invocation = try TraceCommands.search(
            search, scope, settings, range: range, service: service, operation: operation, slowerThan: slowerThan)
        let traces = try Self.decode(Response.self, from: try await run(invocation)).traces ?? []
        return search == .slow
            ? traces.sorted { ($0.durationMs ?? 0) > ($1.durationMs ?? 0) }
            : traces.sorted { ($0.start ?? .distantPast) > ($1.start ?? .distantPast) }
    }
}

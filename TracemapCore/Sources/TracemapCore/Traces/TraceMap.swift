import Foundation

public enum AppInfo {
    public static let name = "Tracemap"
    public static let tagline = "Tempo traces at a glance"
    /// What the tiles count.
    public static let noun = "service"
    public static let dialect = ScopeDialect.traceQL
    public static let datasourceType = "tempo"
    public static let builtinDatasources: [GCXDatasource] = []
    public static let matcherHint = "resource.k8s.namespace.name"
    public static let defaultRefresh = 60
}

public struct Legend: Sendable {
    public let low: String
    public let middle: String
    public let high: String
    /// What a gray tile means in this mode.
    public let unknown: String
}

public enum MapMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case rate, errors, latency

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }

    public var legend: Legend {
        switch self {
        case .rate: Legend(low: "Quiet", middle: "", high: "Busy", unknown: "")
        case .errors: Legend(low: "Few", middle: "Elevated", high: "High", unknown: "")
        case .latency: Legend(low: "Fast", middle: "Slow", high: "Very slow", unknown: "No duration reported")
        }
    }

    public var explanation: String {
        switch self {
        case .rate: "Color and size are both the observed span rate, compared with the busiest service. With sampling, this is less than real traffic."
        case .errors: "Color is the share of observed spans that failed. Size is the observed span rate. A failed span is not always an application failure."
        case .latency: "Color is the chosen duration percentile of observed spans against your thresholds. Size is the observed span rate. Span duration is not end-to-end request time."
        }
    }

    public var help: String {
        switch self {
        case .rate: "Find where requests concentrate."
        case .errors: "Find services whose requests fail."
        case .latency: "Find services that respond slowly."
        }
    }
}

public struct MapSettings: Codable, Equatable, Sendable {
    public var mode = MapMode.errors
    /// Resource attributes that form the hierarchy, outermost first.
    public var grouping = ["resource.k8s.namespace.name"]
    public var window = TimeWindow.fifteen
    /// The attribute that names a tile.
    public var serviceAttribute = "resource.service.name"
    /// Span kinds that count as a request. Empty means every span.
    public var spanKinds = [SpanKind.server]
    public var errorRule = ErrorRule.status
    /// Duration percentile, 0...1.
    public var quantile = 0.95
    /// Share of failed spans where a tile turns elevated, then high.
    public var errorElevated = 0.01
    public var errorHigh = 0.05
    /// Seconds where a tile turns slow, then very slow. Descriptive, not a verdict.
    public var slowSeconds = 0.5
    public var verySlowSeconds = 2.0
    /// Most traces the inspector lists for one service.
    public var traceLimit = 20

    public init() {}

    /// Everything that changes what the backend is asked. A change here drops the data on screen and loads again.
    public var queryKey: String {
        ([String(window.rawValue), serviceAttribute, errorRule.rawValue, String(quantile)] + spanKinds.map(\.rawValue) + ["|"] + grouping)
            .joined(separator: "\u{1F}")
    }

    public var quantileTitle: String { "p" + Format.trimmed(quantile * 100, digits: 1) }
}

/// RED numbers of one entity over one time range. All of them describe observed (possibly sampled) spans.
public struct RED: Sendable, Equatable {
    /// Spans per second.
    public var rate: Double
    /// Failed spans per second.
    public var errorRate: Double
    /// The configured percentile, in seconds. Nil when the backend returned none.
    public var latency: Double?

    public var errorShare: Double { rate > 0 ? min(1, errorRate / rate) : 0 }
}

/// One tile: a service inside its group.
public struct ServiceStats: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    /// Values of the grouping attributes, outermost first. Part of the identity.
    public let group: [String]
    public var red: RED
}

public struct OperationStats: Sendable, Identifiable, Equatable {
    public let name: String
    public var red: RED
    public var id: String { name }
}

/// Everything one scoped refresh returned.
public struct Snapshot: Sendable {
    public let services: [ServiceStats]
    public let range: TimeRange
    public let window: TimeWindow
    /// Resource attributes found inside the scope. Empty when discovery is not available.
    public let attributes: [String]
    /// True when Tempo said it could not look at everything.
    public let partial: Bool
    public let fetchedAt: Date
    /// The scope the data belongs to. Data is never shown under another key.
    public let scopeKey: String

    public init(
        services: [ServiceStats], range: TimeRange, window: TimeWindow, attributes: [String], partial: Bool, fetchedAt: Date,
        scopeKey: String
    ) {
        self.services = services
        self.range = range
        self.window = window
        self.attributes = attributes
        self.partial = partial
        self.fetchedAt = fetchedAt
        self.scopeKey = scopeKey
    }

    public var isEmpty: Bool { services.isEmpty }
    public var groupingCandidates: [String] { attributes }

    public func service(_ id: String?) -> ServiceStats? { services.first { $0.id == id } }

    /// Things the reader must know to not misread the map.
    public func notes(_ settings: MapSettings) -> [String] {
        var notes = ["Numbers describe the spans Tempo stored. With sampling they are lower than real traffic."]
        if partial { notes.append("Tempo returned a partial result. Some spans were not counted.") }
        let silent = services.filter { $0.red.latency == nil }.count
        if silent > 0 { notes.append("\(Format.count(silent, "service")) without a \(settings.quantileTitle) duration. Shown as unknown in latency mode.") }
        return notes
    }

    /// Joins the three aggregates into one entry per entity. The key is every `by` label except the quantile.
    static func join(
        rate: [TraceSeries], errors: [TraceSeries], latency: [TraceSeries], keys: [String]
    ) -> [(values: [String], red: RED)] {
        func index(_ series: [TraceSeries]) -> [[String]: Double] {
            Dictionary(series.map { item in (keys.map { item.labels[$0] ?? "" }, item.value) }, uniquingKeysWith: { first, _ in first })
        }
        let errorByKey = index(errors)
        let latencyByKey = index(latency)
        // Entities come from the rate query. An entity with no error series simply had no failed spans.
        return index(rate).filter { $0.value > 0 }.map { key, value in
            (key, RED(rate: value, errorRate: errorByKey[key] ?? 0, latency: latencyByKey[key]))
        }
    }

    static func services(rate: [TraceSeries], errors: [TraceSeries], latency: [TraceSeries], settings: MapSettings) -> [ServiceStats] {
        let keys = [settings.serviceAttribute] + settings.grouping
        return join(rate: rate, errors: errors, latency: latency, keys: keys).map { values, red in
            let id = zip(keys, values).map { "\($0)=\($1)" }.joined(separator: TreeBuilder.separator)
            return ServiceStats(id: id, name: values[0], group: Array(values.dropFirst()), red: red)
        }
        .sorted { $0.id < $1.id }
    }
}

public enum Loader {
    public static func load(gcx: GCX, scope: ValidatedScope, settings: MapSettings, now: Date = Date()) async throws -> Snapshot {
        let range = TimeRange(window: settings.window, now: now)
        // Attribute discovery is a convenience. The map does not depend on it.
        async let attributes = try? gcx.traceAttributes(scope, settings)
        // Three aggregations over the same instants, computed by Tempo. Nothing is derived from trace search samples.
        async let rate = gcx.traceMetrics(try TraceCommands.metrics(.rate, scope, settings, range: range))
        async let errors = gcx.traceMetrics(try TraceCommands.metrics(.errorRate, scope, settings, range: range))
        async let latency = gcx.traceMetrics(try TraceCommands.metrics(.latency, scope, settings, range: range))
        let (r, e, l) = try await (rate, errors, latency)
        return Snapshot(
            services: Snapshot.services(rate: r.series, errors: e.series, latency: l.series, settings: settings),
            range: range, window: settings.window, attributes: await attributes ?? [],
            partial: r.partial || e.partial || l.partial, fetchedAt: now, scopeKey: scope.key)
    }

    /// RED per operation (span name) of one service, over the same range as the map.
    public static func operations(
        gcx: GCX, scope: ValidatedScope, settings: MapSettings, range: TimeRange, service: ServiceStats
    ) async throws -> [OperationStats] {
        async let rate = gcx.traceMetrics(try TraceCommands.metrics(.rate, scope, settings, range: range, service: service))
        async let errors = gcx.traceMetrics(try TraceCommands.metrics(.errorRate, scope, settings, range: range, service: service))
        async let latency = gcx.traceMetrics(try TraceCommands.metrics(.latency, scope, settings, range: range, service: service))
        let (r, e, l) = try await (rate, errors, latency)
        return Snapshot.join(rate: r.series, errors: e.series, latency: l.series, keys: ["name"])
            .map { OperationStats(name: $0.values[0], red: $0.red) }
            .sorted { $0.red.rate != $1.red.rate ? $0.red.rate > $1.red.rate : $0.name < $1.name }
    }
}

public enum TreeBuilder {
    static let separator = "\u{1F}"

    /// `resource.k8s.namespace.name` reads better as `k8s.namespace.name`.
    public static func short(_ attribute: String) -> String {
        attribute.replacingOccurrences(of: "^(resource|span)\\.", with: "", options: .regularExpression)
    }

    public static func build(_ snapshot: Snapshot, settings: MapSettings, name: String) -> TreeNode {
        let largest = snapshot.services.map(\.red.rate).max() ?? 0

        func leaf(_ service: ServiceStats) -> TreeNode {
            let score = score(service.red, settings, largest: largest)
            return TreeNode(
                id: service.id, name: service.name.isEmpty ? "(no service name)" : service.name, kind: "Service",
                size: Score.tileSize(service.red.rate, largest: largest), score: score.value, entityID: service.id,
                detail: "\(rate(service.red.rate)) · \(score.text)",
                warningCount: Score.isMiddle(score.value) ? 1 : 0, criticalCount: Score.isTop(score.value) ? 1 : 0)
        }

        func level(_ services: [ServiceStats], depth: Int, prefix: String) -> [TreeNode] {
            guard depth < settings.grouping.count else { return services.map(leaf) }
            let attribute = settings.grouping[depth]
            return Dictionary(grouping: services) { $0.group[depth] }.map { value, members in
                let id = prefix + "\(attribute)=\(value)" + separator
                return TreeNode.group(
                    id: "group:" + id, name: value.isEmpty ? "(no \(short(attribute)))" : value, kind: short(attribute),
                    children: level(members, depth: depth + 1, prefix: id), noun: AppInfo.noun)
            }
        }
        let usable = snapshot.services.filter { $0.group.count == settings.grouping.count }
        return TreeNode.group(id: "root", name: name, kind: "Scope", children: level(usable, depth: 0, prefix: ""), noun: AppInfo.noun)
    }

    public static func rate(_ perSecond: Double) -> String {
        perSecond >= 1 ? "\(Format.number(perSecond))/s" : "\(Format.number(perSecond * 60))/min"
    }

    /// The color score of one tile and the words that go with it.
    public static func score(_ red: RED, _ settings: MapSettings, largest: Double) -> (value: Double?, text: String) {
        switch settings.mode {
        case .rate:
            return (Score.relative(red.rate, largest: largest), "observed")
        case .errors:
            return (Score.scaled(red.errorShare, middle: settings.errorElevated, top: settings.errorHigh), "\(Format.percent(red.errorShare)) failed")
        case .latency:
            guard let latency = red.latency else { return (nil, "no duration") }
            return (
                Score.scaled(latency, middle: settings.slowSeconds, top: settings.verySlowSeconds),
                "\(settings.quantileTitle) \(Format.duration(latency))"
            )
        }
    }
}

/// Synthetic data for `--demo`, screenshots, and tests. No backend involved.
public enum Demo {
    public static let scope = Scope(
        name: "Demo", context: "demo", datasourceUID: "demo-tempo", datasourceName: "Tempo",
        matchers: [Matcher(label: "resource.k8s.cluster.name", value: "demo")])

    static let rows: [(String, String, Double, Double, Double?)] = [
        ("api-gateway", "edge", 420, 2.1, 0.18), ("auth", "edge", 160, 0.2, 0.06),
        ("checkout", "shop", 95, 6.8, 0.92), ("cart", "shop", 140, 0.4, 0.11), ("catalog", "shop", 310, 0.9, 0.24),
        ("search", "shop", 75, 0.1, 2.6), ("payments", "payments", 48, 3.9, 1.4), ("ledger", "payments", 22, 0, 0.35),
        ("fraud-check", "payments", 31, 0.2, 0.71), ("email-worker", "async", 9, 0, nil), ("thumbnailer", "async", 4, 0.3, 4.2),
    ]

    public static func snapshot(settings: MapSettings = MapSettings(), now: Date = Date()) -> Snapshot {
        let grouped = !settings.grouping.isEmpty
        let services = rows.map { name, namespace, rate, errors, latency in
            let group = grouped ? [namespace] + Array(repeating: "", count: settings.grouping.count - 1) : []
            let id = (["\(settings.serviceAttribute)=\(name)"] + zip(settings.grouping, group).map { "\($0)=\($1)" }).joined(separator: TreeBuilder.separator)
            return ServiceStats(id: id, name: name, group: group, red: RED(rate: rate, errorRate: errors, latency: latency))
        }
        return Snapshot(
            services: services, range: TimeRange(window: settings.window, now: now), window: settings.window,
            attributes: ["resource.k8s.namespace.name", "resource.k8s.cluster.name", "resource.deployment.environment.name"],
            partial: false, fetchedAt: now, scopeKey: scope.key)
    }

    public static func operations(_ service: ServiceStats) -> [OperationStats] {
        [("GET /\(service.name)/{id}", 0.55, 0.8), ("POST /\(service.name)", 0.3, 1.6), ("GET /healthz", 0.15, 0.05)].map { name, share, factor in
            OperationStats(
                name: name,
                red: RED(rate: service.red.rate * share, errorRate: service.red.errorRate * share * factor, latency: service.red.latency.map { $0 * factor }))
        }
    }

    public static func traces(_ service: ServiceStats, now: Date = Date()) -> [TraceSummary] {
        (0..<8).map { index in
            TraceSummary(
                traceID: String(format: "%032x", 0x5a17_0000 + index * 7919), rootServiceName: "api-gateway",
                rootTraceName: "POST /\(service.name)", startTimeUnixNano: String(format: "%.0f", (now.timeIntervalSince1970 - Double(index) * 53) * 1_000_000_000),
                durationMs: ((service.red.latency ?? 0.2) * 1000 * (1.6 - Double(index) * 0.12)).rounded())
        }
    }
}

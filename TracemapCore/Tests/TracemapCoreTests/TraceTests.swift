import Foundation
import Testing

@testable import TracemapCore

let now = ISO8601DateFormatter().date(from: "2026-12-07T10:00:00Z")!.addingTimeInterval(0.7)

func payments() throws -> ValidatedScope {
    try scope([
        Matcher(label: "resource.k8s.cluster.name", value: "prod-east"),
        Matcher(label: "resource.k8s.namespace.name", op: .regex, value: "pay.+"),
    ]).validated(for: AppInfo.dialect)
}

let scoped = #"resource.k8s.cluster.name = "prod-east" && resource.k8s.namespace.name =~ "pay.+""#

/// What `gcx traces metrics --instant -o json` prints.
func metricsFixture(_ rows: [(String, String?, Double?)], quantile: Bool = false) -> String {
    let series = rows.map { service, namespace, value in
        var labels = [#"{"key":"resource.service.name","value":{"stringValue":"\#(service)"}}"#]
        if let namespace { labels.append(#"{"key":"resource.k8s.namespace.name","value":{"stringValue":"\#(namespace)"}}"#) }
        if quantile { labels.append(#"{"key":"p","value":{"doubleValue":0.95}}"#) }
        let number = value.map { #","value":\#($0)"# } ?? ""
        return #"{"labels":[\#(labels.joined(separator: ","))],"timestampMs":"1796637600000"\#(number)}"#
    }
    return #"{"series":[\#(series.joined(separator: ","))],"metrics":{"inspectedBytes":"1234"}}"#
}

@Suite struct TraceQueryTests {
    @Test func redExpressionsCarryTheWholeScope() throws {
        let scope = try payments()
        let settings = MapSettings()
        let by = "by (resource.service.name, resource.k8s.namespace.name)"
        #expect(try TraceCommands.metricsExpression(.rate, scope, settings) == "{ \(scoped) && kind = server } | rate() \(by)")
        #expect(
            try TraceCommands.metricsExpression(.errorRate, scope, settings)
                == "{ \(scoped) && kind = server && status = error } | rate() \(by)")
        #expect(
            try TraceCommands.metricsExpression(.latency, scope, settings)
                == "{ \(scoped) && kind = server } | quantile_over_time(duration, 0.95) \(by)")
    }

    @Test func allThreeAggregatesShareOneTimeRange() throws {
        let scope = try payments()
        let range = TimeRange(window: .fifteen, now: now)
        #expect(range.end.timeIntervalSince(range.start) == 900)
        let calls = try [TraceCommands.Aggregate.rate, .errorRate, .latency].map {
            try TraceCommands.metrics($0, scope, MapSettings(), range: range).arguments
        }
        for arguments in calls {
            #expect(arguments[0...4] == ["--agent", "traces", "metrics", "-d", "ds-1"])
            #expect(arguments[5] == "--expr" && arguments[7] == "--instant")
            #expect(arguments.suffix(8) == ["--from", "2026-12-07T09:45:00Z", "--to", "2026-12-07T10:00:00Z", "--context", "prod", "-o", "json"])
        }
    }

    @Test func mappingChangesTheExpression() throws {
        var settings = MapSettings()
        settings.spanKinds = [.server, .consumer]
        settings.errorRule = .http5xx
        settings.grouping = []
        settings.serviceAttribute = "resource.app"
        settings.quantile = 0.99
        #expect(
            try TraceCommands.metricsExpression(.errorRate, try payments(), settings)
                == "{ \(scoped) && (kind = server || kind = consumer) && span.http.response.status_code >= 500 } | rate() by (resource.app)")
        #expect(try TraceCommands.metricsExpression(.latency, try payments(), settings).contains("quantile_over_time(duration, 0.99)"))
        settings.spanKinds = []
        #expect(try TraceCommands.metricsExpression(.rate, try payments(), settings) == "{ \(scoped) } | rate() by (resource.app)")
    }

    @Test func unsafeAttributesNeverReachAQuery() throws {
        var settings = MapSettings()
        settings.serviceAttribute = "resource.service.name) | rate() by (x"
        #expect(throws: TraceQueryError.self) { try TraceCommands.metricsExpression(.rate, try payments(), settings) }
        settings = MapSettings()
        settings.grouping = ["namespace"]
        #expect(throws: TraceQueryError.invalidAttribute("namespace")) { try TraceCommands.metricsExpression(.rate, try payments(), settings) }
    }

    @Test func drillDownKeepsScopeAndEntityIdentity() throws {
        let scope = try payments()
        let settings = MapSettings()
        let service = ServiceStats(id: "x", name: #"api "v2""#, group: [""], red: RED(rate: 1, errorRate: 0, latency: 0.8))
        let identity = #"resource.service.name = "api \"v2\"" && resource.k8s.namespace.name = nil"#
        #expect(
            try TraceCommands.metricsExpression(.rate, scope, settings, service: service)
                == "{ \(scoped) && kind = server && \(identity) } | rate() by (name)")
        #expect(
            try TraceCommands.searchExpression(.failed, scope, settings, service: service, operation: "GET /x", slowerThan: nil)
                == "{ \(scoped) && kind = server && \(identity) && name = \"GET /x\" && status = error }")
        #expect(
            try TraceCommands.searchExpression(.slow, scope, settings, service: service, operation: nil, slowerThan: 0.8)
                == "{ \(scoped) && kind = server && \(identity) && duration > 800ms }")
        let arguments = try TraceCommands.search(
            .recent, scope, settings, range: TimeRange(window: .five, now: now), service: service, operation: nil, slowerThan: nil
        ).arguments
        #expect(arguments[1...2] == ["traces", "query"])
        #expect(arguments[arguments.firstIndex(of: "--limit")! + 1] == "20")
        #expect(arguments.contains("--from") && arguments.contains("--to"))
        // Whole traces are never fetched.
        #expect(!arguments.contains("get"))
    }

    @Test func loaderOnlySendsScopedCommands() async throws {
        let runner = MockRunner { arguments in
            let expression = arguments.firstIndex(of: "--expr").map { arguments[$0 + 1] } ?? ""
            let json: String
            if arguments.contains("labels") {
                json = #"{"scopes":[{"name":"resource","tags":["k8s.namespace.name","service.name","bad name"]}]}"#
            } else if expression.contains("quantile_over_time") {
                json = metricsFixture([("api", "payments", 0.42), ("worker", "payments", 2.5)], quantile: true)
            } else if expression.contains("status = error") {
                json = metricsFixture([("api", "payments", 2)])
            } else {
                json = metricsFixture([("api", "payments", 40), ("worker", "payments", 5), ("api", "checkout", 10), ("idle", "payments", nil)])
            }
            return GCXResult(exitCode: 0, stdout: Data(json.utf8))
        }
        let snapshot = try await Loader.load(gcx: gcx(runner), scope: try payments(), settings: MapSettings(), now: now)
        #expect(runner.calls.count == 4)
        #expect(runner.maxConcurrent <= 2)
        for call in runner.calls {
            #expect(call.contains { $0.contains(scoped) })
            #expect(call.contains("ds-1") && call.contains("prod"))
        }
        #expect(snapshot.attributes == ["resource.k8s.namespace.name", "resource.service.name"])
        #expect(snapshot.services.count == 3)
        let api = snapshot.services.first { $0.name == "api" && $0.group == ["payments"] }!
        #expect(api.red == RED(rate: 40, errorRate: 2, latency: 0.42))
        #expect(api.red.errorShare == 0.05)
        // Same service name in another namespace is another tile, with no failed spans and no duration.
        let other = snapshot.services.first { $0.group == ["checkout"] }!
        #expect(other.id != api.id && other.red.errorRate == 0 && other.red.latency == nil)
        #expect(snapshot.scopeKey == (try payments()).key)
    }

    @Test func unavailableMetricsAreReportedNotReplaced() async throws {
        let runner = MockRunner { arguments in
            arguments.contains("labels")
                ? GCXResult(exitCode: 0, stdout: Data(#"{"scopes":[]}"#.utf8))
                : ErrorTests.failure("Endpoint not available", details: "metrics generator is disabled")
        }
        await #expect(throws: GCXError.unavailable("metrics generator is disabled\nRun `gcx login`")) {
            try await Loader.load(gcx: gcx(runner), scope: try payments(), settings: MapSettings(), now: now)
        }
        // No fallback to trace search to fake the numbers.
        #expect(!runner.calls.contains { $0.contains("query") })
    }
}

@Suite struct TraceModelTests {
    func snapshot() -> Snapshot {
        let services = [
            ServiceStats(id: "a", name: "api", group: ["payments"], red: RED(rate: 40, errorRate: 2, latency: 0.42)),
            ServiceStats(id: "b", name: "worker", group: ["payments"], red: RED(rate: 5, errorRate: 0, latency: 2.5)),
            ServiceStats(id: "c", name: "api", group: ["checkout"], red: RED(rate: 10, errorRate: 0, latency: nil)),
        ]
        return Snapshot(
            services: services, range: TimeRange(window: .fifteen, now: now), window: .fifteen, attributes: [], partial: true,
            fetchedAt: now, scopeKey: "k")
    }

    @Test func treeGroupsAndScoresEachMode() {
        var settings = MapSettings()
        let tree = TreeBuilder.build(snapshot(), settings: settings, name: "Scope")
        #expect(tree.count == 3)
        #expect(tree.children.map(\.name) == ["payments", "checkout"])
        #expect(tree.children[0].kind == "k8s.namespace.name")
        #expect(tree.find("a")?.score == 1)
        #expect(tree.find("a")?.detail == "40/s · 5% failed")
        #expect(tree.find("c")?.score == 0)

        settings.mode = .latency
        let latency = TreeBuilder.build(snapshot(), settings: settings, name: "Scope")
        #expect(latency.find("a")!.score! < 0.5)
        #expect(latency.find("b")?.score == 1)
        #expect(latency.find("b")?.detail == "5/s · p95 2.5s")
        // No duration is unknown, not fast.
        #expect(latency.find("c")?.score == nil)

        settings.mode = .rate
        #expect(TreeBuilder.build(snapshot(), settings: settings, name: "Scope").find("a")?.score == 1)
        #expect(TreeBuilder.rate(0.2) == "12/min")
    }

    @Test func notesExplainSamplingAndPartialResults() {
        let notes = snapshot().notes(MapSettings())
        #expect(notes.count == 3)
        #expect(notes[0].contains("sampling"))
        #expect(notes[1].contains("partial"))
    }

    @Test func decodesTraceSearchAndBuildsExploreLinks() async throws {
        let json = #"""
            {"traces":[
              {"traceID":"0af7651916cd43dd8448eb211c80319c","rootServiceName":"gateway","rootTraceName":"GET /pay","startTimeUnixNano":"1796637600000000000","durationMs":120},
              {"traceID":"1af7651916cd43dd8448eb211c80319c","rootServiceName":"gateway","startTimeUnixNano":"1796637660000000000","durationMs":2400}
            ]}
            """#
        let service = ServiceStats(id: "a", name: "api", group: ["payments"], red: RED(rate: 1, errorRate: 0, latency: 1))
        let client = gcx(MockRunner(json: json))
        let range = TimeRange(window: .fifteen, now: now)
        let recent = try await client.traces(.recent, try payments(), MapSettings(), range: range, service: service, operation: nil, slowerThan: nil)
        #expect(recent.map(\.durationMs) == [2400, 120])
        let slow = try await client.traces(.slow, try payments(), MapSettings(), range: range, service: service, operation: nil, slowerThan: 1)
        #expect(slow.first?.durationMs == 2400)

        let url = recent[0].exploreURL(server: "https://grafana.example/", datasourceUID: "ds-1")
        #expect(url?.host == "grafana.example" && url?.path == "/explore")
        #expect(url?.absoluteString.contains("1af7651916cd43dd8448eb211c80319c") == true)
        #expect(recent[0].exploreURL(server: nil, datasourceUID: "ds-1") == nil)
        let odd = TraceSummary(traceID: "\"}]}", rootServiceName: nil, rootTraceName: nil, startTimeUnixNano: nil, durationMs: nil)
        #expect(odd.exploreURL(server: "https://grafana.example", datasourceUID: "ds-1") == nil)
    }

    @Test func demoIsSelfConsistent() throws {
        let demo = Demo.snapshot(now: now)
        #expect(demo.services.count == 11)
        #expect(TreeBuilder.build(demo, settings: MapSettings(), name: "Demo").count == 11)
        #expect((try? Demo.scope.validated(for: AppInfo.dialect)) != nil)
        #expect(Demo.operations(demo.services[0]).count == 3)
        var flat = MapSettings()
        flat.grouping = []
        #expect(TreeBuilder.build(Demo.snapshot(settings: flat, now: now), settings: flat, name: "Demo").children.count == 11)
    }
}

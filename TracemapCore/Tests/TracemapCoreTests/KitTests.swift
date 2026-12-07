import CoreGraphics
import Foundation
import Testing

@testable import TracemapCore

/// Stands in for the gcx executable. Records every call and answers from a closure.
final class MockRunner: GCXRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var active = 0
    private var peak = 0
    let delay: UInt64
    let respond: @Sendable ([String]) throws -> GCXResult

    init(delay: UInt64 = 0, respond: @escaping @Sendable ([String]) throws -> GCXResult) {
        self.delay = delay
        self.respond = respond
    }

    convenience init(json: String) {
        self.init { _ in GCXResult(exitCode: 0, stdout: Data(json.utf8)) }
    }

    var calls: [[String]] { lock.withLock { recorded } }
    var maxConcurrent: Int { lock.withLock { peak } }

    func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> GCXResult {
        lock.withLock {
            recorded.append(arguments)
            active += 1
            peak = max(peak, active)
        }
        defer { lock.withLock { active -= 1 } }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        return try respond(arguments)
    }
}

func gcx(_ runner: MockRunner, maxConcurrent: Int = 2) -> GCX {
    GCX(runner: runner, executable: URL(fileURLWithPath: "/opt/homebrew/bin/gcx"), maxConcurrent: maxConcurrent)
}

func scope(_ matchers: [Matcher], uid: String = "ds-1") -> Scope {
    Scope(name: "Payments Production", context: "prod", datasourceUID: uid, datasourceName: "Main", matchers: matchers)
}

@Suite struct LocatorTests {
    @Test func findsHomebrewWithoutPath() throws {
        let url = try GCXLocator.locate(override: nil, home: "/Users/me", path: "/usr/bin:/bin") { $0 == "/opt/homebrew/bin/gcx" }
        #expect(url.path == "/opt/homebrew/bin/gcx")
    }

    @Test func findsLocalBin() throws {
        let url = try GCXLocator.locate(override: "", home: "/Users/me", path: nil) { $0 == "/Users/me/.local/bin/gcx" }
        #expect(url.path == "/Users/me/.local/bin/gcx")
    }

    @Test func overrideIsTheOnlyCandidate() {
        #expect(throws: GCXError.notInstalled(searched: ["/custom/gcx"])) {
            try GCXLocator.locate(override: "/custom/gcx", home: "/Users/me", path: nil) { $0 == "/opt/homebrew/bin/gcx" }
        }
    }

    @Test func reportsWhereItLooked() {
        do {
            _ = try GCXLocator.locate(override: nil, home: "/Users/me", path: "/a") { _ in false }
            Issue.record("expected an error")
        } catch GCXError.notInstalled(let searched) {
            #expect(searched.first == "/a/gcx")
            #expect(searched.contains("/usr/local/bin/gcx"))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }
}

@Suite struct ErrorTests {
    static func failure(_ summary: String, exit: Int32 = 1, details: String = "boom") -> GCXResult {
        let json = #"{"type":"gcx.error","schema_version":"1","error":{"summary":"\#(summary)","exitCode":\#(exit),"details":"\#(details)","suggestions":["Run `gcx login`"]}}"#
        return GCXResult(exitCode: exit, stdout: Data(json.utf8))
    }

    @Test func classifiesByExitCodeAndSummary() {
        #expect(GCXError.classify(Self.failure("API error", exit: 3)).isAuthentication)
        #expect(GCXError.classify(Self.failure("Authentication failed")).isAuthentication)
        #expect(GCXError.classify(Self.failure("Invalid configuration")) == .configuration("boom\nRun `gcx login`"))
        #expect(GCXError.classify(Self.failure("Network error")) == .network("boom\nRun `gcx login`"))
        #expect(GCXError.classify(Self.failure("Endpoint not available")) == .unavailable("boom\nRun `gcx login`"))
        #expect(GCXError.classify(Self.failure("Invalid query")) == .invalidQuery("boom\nRun `gcx login`"))
    }

    @Test func fallsBackToStderr() {
        let result = GCXResult(exitCode: 1, stdout: Data(), stderr: Data("Error: something odd".utf8))
        #expect(GCXError.classify(result) == .failed(exitCode: 1, summary: "gcx failed", detail: "Error: something odd"))
    }

    @Test func redactsCredentials() {
        let text = Redactor.redact(
            "Authorization: Bearer abc.def-123 token=glsa_SECRETsecret_1234 https://user:pass@grafana.example/api?api_key=xyz")
        for secret in ["abc.def-123", "glsa_SECRET", "user:pass", "xyz"] { #expect(!text.contains(secret)) }
        #expect(GCXError.classify(Self.failure("API error", details: "sent Bearer abc123")).recoverySuggestion?.contains("abc123") == false)
    }
}

@Suite struct ScopeTests {
    @Test func rejectsEmptyAndUnrestrictedScopes() {
        #expect(throws: ScopeError.noMatchers) { try scope([]).validated(for: .labels) }
        #expect(throws: ScopeError.unrestricted) { try scope([Matcher(label: "namespace", op: .notEqual, value: "x")]).validated(for: .labels) }
        #expect(throws: ScopeError.unrestricted) { try scope([Matcher(label: "namespace", value: "")]).validated(for: .labels) }
        for pattern in [".*", ".+", "(.*)", "a|", "x*"] {
            #expect(throws: ScopeError.unrestricted) { try scope([Matcher(label: "namespace", op: .regex, value: pattern)]).validated(for: .labels) }
        }
        #expect(throws: ScopeError.missingContext) {
            try Scope(name: "x", datasourceUID: "u", matchers: [Matcher(label: "a", value: "b")]).validated(for: .labels)
        }
        #expect(throws: ScopeError.missingDatasource) {
            try Scope(name: "x", context: "c", matchers: [Matcher(label: "a", value: "b")]).validated(for: .labels)
        }
    }

    @Test func rejectsUnsafeNamesAndValues() {
        #expect(throws: ScopeError.invalidLabel("name space")) { try scope([Matcher(label: "name space", value: "x")]).validated(for: .labels) }
        #expect(throws: ScopeError.invalidLabel("a\"}")) { try scope([Matcher(label: "a\"}", value: "x")]).validated(for: .labels) }
        #expect(throws: ScopeError.invalidLabel("namespace")) { try scope([Matcher(label: "namespace", value: "x")]).validated(for: .traceQL) }
        #expect(throws: ScopeError.invalidValue(label: "a")) { try scope([Matcher(label: "a", value: "x\ny")]).validated(for: .labels) }
        #expect(throws: ScopeError.invalidRegex(label: "a")) { try scope([Matcher(label: "a", op: .regex, value: "pay(")]).validated(for: .labels) }
        #expect(throws: ScopeError.invalidDatasource("../x")) { try scope([Matcher(label: "a", value: "b")], uid: "../x").validated(for: .labels) }
    }

    @Test func rendersEveryMatcherAndEscapesValues() throws {
        let valid = try scope([
            Matcher(label: "cluster", value: "prod-east"),
            Matcher(label: "namespace", op: .regex, value: "pay.+"),
            Matcher(label: "team", op: .notEqual, value: #"a"b\c"#),
        ]).validated(for: .labels)
        #expect(valid.labelMatchers == [#"cluster="prod-east""#, #"namespace=~"pay.+""#, #"team!="a\"b\\c""#])

        let traces = try scope([
            Matcher(label: "resource.k8s.cluster.name", value: "prod-east"),
            Matcher(label: "span.http.route", op: .notRegex, value: "/health.*"),
        ]).validated(for: .traceQL)
        #expect(traces.traceQLConditions == [#"resource.k8s.cluster.name = "prod-east""#, #"span.http.route !~ "/health.*""#])
    }

    @Test func keyChangesWithConnectionAndMatchers() {
        let base = scope([Matcher(label: "a", value: "1"), Matcher(label: "b", value: "2")])
        var reordered = base
        reordered.matchers.reverse()
        var other = base
        other.matchers[0].value = "9"
        var moved = base
        moved.context = "staging"
        #expect(base.key == reordered.key)
        #expect(base.key != other.key)
        #expect(base.key != moved.key)
    }

    @Test func storeRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("scopes.json")
        let store = ScopeStore(url: url)
        #expect(store.load().isEmpty)
        let saved = [scope([Matcher(label: "namespace", op: .regex, value: "pay.+")])]
        try store.save(saved)
        let loaded = store.load()
        #expect(loaded.map(\.id) == saved.map(\.id))
        #expect(loaded[0].key == saved[0].key)
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains(#""operator" : "=~""#))
    }

    @Test func importReplacesScopesAndKeepsABackup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ScopeStore(url: folder.appendingPathComponent("scopes.json"))
        try store.save([scope([Matcher(label: "namespace", value: "old")])])
        let incoming = [scope([Matcher(label: "namespace", value: "new")])]
        let result = try store.replace(with: store.encode(incoming), dialect: .labels)
        #expect(result.map(\.id) == incoming.map(\.id))
        #expect(store.load().map(\.key) == incoming.map(\.key))
        let backups = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("scopes-backup-") }
        #expect(backups.count == 1)
    }

    @Test func importRefusesBadFilesAndChangesNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ScopeStore(url: folder.appendingPathComponent("scopes.json"))
        let kept = [scope([Matcher(label: "namespace", value: "keep")])]
        try store.save(kept)

        #expect(throws: ScopeFileError.unreadable) { try store.replace(with: Data("{}".utf8), dialect: .labels) }
        #expect(throws: ScopeFileError.unsupportedVersion(2)) {
            try store.replace(with: Data(#"{"version":2,"scopes":[]}"#.utf8), dialect: .labels)
        }
        let one = scope([Matcher(label: "namespace", value: "a")])
        #expect(throws: ScopeFileError.duplicateID) { try store.replace(with: store.encode([one, one]), dialect: .labels) }
        let everything = try store.encode([scope([Matcher(label: "namespace", op: .regex, value: ".*")])])
        #expect(throws: ScopeFileError.self) { try store.replace(with: everything, dialect: .labels) }
        #expect(store.load().map(\.key) == kept.map(\.key))
    }

    @Test func importAcceptsAFileWithoutADatasourceName() throws {
        let json = """
            {"version":1,"scopes":[{"id":"D74453B8-06B6-4AD8-870F-9A10B8FA9AA1","name":"A","context":"prod",
             "datasourceUID":"abc","matchers":[{"label":"namespace","operator":"=","value":"a"}]}]}
            """
        let scopes = try ScopeStore(url: URL(fileURLWithPath: "/dev/null")).decode(Data(json.utf8), dialect: .labels)
        #expect(scopes.first?.datasourceName == "abc")
    }
}

@Suite struct GCXTests {
    @Test func listsContextsAndDatasourcesWithExplicitContext() async throws {
        let runner = MockRunner { arguments in
            let json =
                arguments.contains("list-contexts")
                ? #"{"contexts":[{"current":true,"name":"default"},{"current":false,"name":"prod","server":"https://g.example"}]}"#
                : #"{"datasources":[{"uid":"abc","name":"Main","type":"loki","url":"","access":"proxy","default":false,"readOnly":false}]}"#
            return GCXResult(exitCode: 0, stdout: Data(json.utf8))
        }
        let client = gcx(runner)
        let contexts = try await client.contexts()
        #expect(contexts.map(\.name) == ["default", "prod"])
        #expect(contexts[1].server == "https://g.example")
        let sources = try await client.datasources(context: "prod", type: "loki")
        #expect(sources == [GCXDatasource(uid: "abc", name: "Main", type: "loki")])
        #expect(runner.calls[1] == ["--agent", "datasources", "list", "--type", "loki", "--context", "prod", "-o", "json"])
        // Nothing ever switches the global context.
        #expect(!runner.calls.joined().contains("use-context"))
    }

    @Test func missingExecutableFailsBeforeRunning() async {
        let runner = MockRunner(json: "{}")
        let client = GCX(runner: runner, executable: nil)
        await #expect(throws: GCXError.self) { try await client.contexts() }
        #expect(runner.calls.isEmpty)
    }

    @Test func surfacesAuthFailuresAndMalformedOutput() async {
        let expired = gcx(MockRunner { _ in ErrorTests.failure("Authentication failed", exit: 3) })
        do {
            _ = try await expired.contexts()
            Issue.record("expected an error")
        } catch {
            #expect((error as? GCXError)?.isAuthentication == true)
            #expect((error as? GCXError)?.recoverySuggestion?.contains("gcx login") == true)
        }
        let garbage = gcx(MockRunner(json: "<html>login</html>"))
        do {
            _ = try await garbage.contexts()
            Issue.record("expected an error")
        } catch GCXError.malformed {
        } catch {
            Issue.record("unexpected \(error)")
        }
        #expect(await expired.diagnostics.last?.failure != nil)
    }

    @Test func boundsConcurrency() async throws {
        let runner = MockRunner(delay: 20_000_000) { _ in GCXResult(exitCode: 0, stdout: Data(#"{"contexts":[]}"#.utf8)) }
        let client = gcx(runner, maxConcurrent: 2)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await client.contexts() } }
            try await group.waitForAll()
        }
        #expect(runner.calls.count == 8)
        #expect(runner.maxConcurrent <= 2)
    }

    @Test func cancellationStopsTheCall() async {
        let runner = MockRunner(delay: 5_000_000_000) { _ in GCXResult(exitCode: 0, stdout: Data("{}".utf8)) }
        let client = gcx(runner)
        let task = Task { try await client.contexts() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }

    @Test func realProcessTimesOutAndSeparatesStreams() async throws {
        let runner = ProcessRunner()
        let shell = URL(fileURLWithPath: "/bin/sh")
        let ok = try await runner.run(executable: shell, arguments: ["-c", "echo out; echo err >&2; exit 4"], timeout: 5)
        #expect(ok.exitCode == 4)
        #expect(String(decoding: ok.stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: ok.stderr, as: UTF8.self) == "err\n")
        await #expect(throws: GCXError.timedOut(seconds: 1)) {
            try await runner.run(executable: shell, arguments: ["-c", "sleep 30"], timeout: 1)
        }
        await #expect(throws: GCXError.outputTooLarge(megabytes: 0)) {
            try await ProcessRunner(maxOutputBytes: 1000).run(executable: shell, arguments: ["-c", "head -c 100000 /dev/zero"], timeout: 5)
        }
    }
}

@Suite struct TreemapTests {
    @Test func tilesFillTheRectangle() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        let rects = Treemap.squarify([6, 6, 4, 3, 2, 2, 1], in: rect)
        let area = rects.reduce(0) { $0 + $1.width * $1.height }
        #expect(abs(area - rect.width * rect.height) < 0.01)
        #expect(rects.allSatisfy { rect.insetBy(dx: -0.01, dy: -0.01).contains($0) })
    }

    @Test func scoresScaleAndGroupsTakeTheirWorstChild() {
        #expect(Score.scaled(0.5, middle: 1, top: 24) == 0.25)
        #expect(Score.scaled(1, middle: 1, top: 24) == 0.5)
        #expect(Score.scaled(48, middle: 1, top: 24) == 1)
        #expect(Score.tileSize(1, largest: 1000) == 20)
        let children = [
            TreeNode(id: "a", name: "a", kind: "x", size: 1, score: nil, entityID: "a"),
            TreeNode(id: "b", name: "b", kind: "x", size: 3, score: 0.5, entityID: "b", warningCount: 1),
        ]
        let group = TreeNode.group(id: "g", name: "g", kind: "Group", children: children, noun: "thing")
        #expect(group.score == 0.5)
        #expect(group.children.map(\.id) == ["b", "a"])
        #expect(group.detail == "2 things")
        #expect(TreeNode.group(id: "g", name: "g", kind: "Group", children: [children[0]], noun: "thing").score == nil)
        #expect(group.leaf(forEntity: "a")?.id == "a")
    }
}

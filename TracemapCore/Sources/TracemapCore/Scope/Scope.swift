import Foundation

public enum MatchOperator: String, Codable, CaseIterable, Sendable, Identifiable {
    case equal = "="
    case notEqual = "!="
    case regex = "=~"
    case notRegex = "!~"

    public var id: String { rawValue }
    var isPositive: Bool { self == .equal || self == .regex }
}

public struct Matcher: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var label: String
    public var op: MatchOperator
    public var value: String

    public init(id: UUID = UUID(), label: String, op: MatchOperator = .equal, value: String) {
        self.id = id
        self.label = label
        self.op = op
        self.value = value
    }

    enum CodingKeys: String, CodingKey { case label, op = "operator", value }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID()
        label = try container.decode(String.self, forKey: .label)
        op = try container.decode(MatchOperator.self, forKey: .op)
        value = try container.decode(String.self, forKey: .value)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(op, forKey: .op)
        try container.encode(value, forKey: .value)
    }
}

/// How a backend spells label names and matchers.
public enum ScopeDialect: Sendable {
    /// Prometheus-style selectors: Alertmanager filters and Loki stream selectors.
    case labels
    /// TraceQL attributes such as `resource.k8s.namespace.name`.
    case traceQL
}

/// A named, reusable restriction: which connection, which data source, and which subset of its telemetry.
public struct Scope: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    /// gcx context name.
    public var context: String
    public var datasourceUID: String
    /// Shown in the UI. The UID is what queries use.
    public var datasourceName: String
    public var matchers: [Matcher]

    public init(
        id: UUID = UUID(), name: String = "", context: String = "", datasourceUID: String = "",
        datasourceName: String = "", matchers: [Matcher] = []
    ) {
        self.id = id
        self.name = name
        self.context = context
        self.datasourceUID = datasourceUID
        self.datasourceName = datasourceName
        self.matchers = matchers
    }

    enum CodingKeys: String, CodingKey { case id, name, context, datasourceUID, datasourceName, matchers }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        context = try container.decode(String.self, forKey: .context)
        datasourceUID = try container.decode(String.self, forKey: .datasourceUID)
        // Only used for display, so a hand-written file may leave it out.
        datasourceName = try container.decodeIfPresent(String.self, forKey: .datasourceName) ?? datasourceUID
        matchers = try container.decode([Matcher].self, forKey: .matchers)
    }

    /// Identifies the data a scope selects. Cached data is only reused under the same key.
    public var key: String {
        let rendered = matchers.map { "\($0.label)\($0.op.rawValue)\($0.value)" }.sorted().joined(separator: "\u{1F}")
        return [context, datasourceUID, rendered].joined(separator: "\u{1E}")
    }

    /// One line for the toolbar and tooltips, such as `cluster="prod", namespace="payments"`.
    public var summary: String {
        matchers.map { "\($0.label)\($0.op.rawValue)\"\($0.value)\"" }.joined(separator: ", ")
    }

    /// The only way to get a scope that queries accept.
    public func validated(for dialect: ScopeDialect) throws -> ValidatedScope {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { throw ScopeError.missingName }
        if context.isEmpty { throw ScopeError.missingContext }
        if datasourceUID.isEmpty { throw ScopeError.missingDatasource }
        guard datasourceUID.range(of: "^[A-Za-z0-9_.:-]+$", options: .regularExpression) != nil else {
            throw ScopeError.invalidDatasource(datasourceUID)
        }
        if matchers.isEmpty { throw ScopeError.noMatchers }

        let labelPattern =
            switch dialect {
            case .labels: "^[A-Za-z_][A-Za-z0-9_]*$"
            case .traceQL: "^(resource|span)\\.[A-Za-z_][A-Za-z0-9_.-]*$"
            }
        for matcher in matchers {
            guard matcher.label.range(of: labelPattern, options: .regularExpression) != nil else {
                throw ScopeError.invalidLabel(matcher.label)
            }
            if matcher.value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                throw ScopeError.invalidValue(label: matcher.label)
            }
            if matcher.op == .regex || matcher.op == .notRegex {
                guard (try? NSRegularExpression(pattern: matcher.value)) != nil else {
                    throw ScopeError.invalidRegex(label: matcher.label)
                }
            }
        }
        // At least one matcher must actually narrow the data. `x!="a"` or `x=~".*"` alone still match everything.
        guard matchers.contains(where: Self.restricts) else { throw ScopeError.unrestricted }
        return ValidatedScope(scope: self, dialect: dialect)
    }

    static func restricts(_ matcher: Matcher) -> Bool {
        switch matcher.op {
        case .equal:
            return !matcher.value.isEmpty
        case .regex:
            // A regex that accepts the empty string also accepts series without the label.
            guard let regex = try? NSRegularExpression(pattern: "^(?:\(matcher.value))$") else { return false }
            if regex.firstMatch(in: "", range: NSRange(location: 0, length: 0)) != nil { return false }
            // `.+` and friends match every value.
            let wildcards = CharacterSet(charactersIn: ".+*?()|^$")
            return !matcher.value.unicodeScalars.allSatisfy(wildcards.contains)
        case .notEqual, .notRegex:
            return false
        }
    }
}

public enum ScopeError: Error, Equatable, LocalizedError {
    case missingName, missingContext, missingDatasource, noMatchers, unrestricted
    case invalidDatasource(String)
    case invalidLabel(String)
    case invalidValue(label: String)
    case invalidRegex(label: String)

    public var errorDescription: String? {
        switch self {
        case .missingName: "Give the scope a name."
        case .missingContext: "Choose a gcx context."
        case .missingDatasource: "Choose a data source."
        case .noMatchers: "Add at least one matcher. A scope without matchers would query everything."
        case .unrestricted:
            "Add a matcher that narrows the data, such as namespace = payments. Negative or match-all matchers alone still select everything."
        case .invalidDatasource(let uid): "\"\(uid)\" is not a valid data source UID."
        case .invalidLabel(let label): "\"\(label)\" is not a valid name for this backend."
        case .invalidValue(let label): "The value for \(label) contains control characters."
        case .invalidRegex(let label): "The value for \(label) is not a valid regular expression."
        }
    }
}

/// Proof that a scope passed validation. Telemetry queries take this type, never a raw `Scope`.
public struct ValidatedScope: Sendable, Hashable {
    public let scope: Scope
    public let dialect: ScopeDialect

    init(scope: Scope, dialect: ScopeDialect) {
        self.scope = scope
        self.dialect = dialect
    }

    public var key: String { scope.key }

    /// `label="value"` terms for a Loki selector or Alertmanager filters. Every matcher is rendered.
    public var labelMatchers: [String] {
        scope.matchers.map { "\($0.label)\($0.op.rawValue)\(Self.quote($0.value))" }
    }

    /// `resource.x = "value"` terms for a TraceQL spanset filter. Every matcher is rendered.
    public var traceQLConditions: [String] {
        scope.matchers.map { "\($0.label) \($0.op.rawValue) \(Self.quote($0.value))" }
    }

    /// A double-quoted string literal. Backslashes and quotes cannot break out of it.
    public static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Scopes live in one small JSON file owned by the app. The layout is the same in Alertmap, Logmap, and Tracemap.
public enum ScopeFileError: LocalizedError, Equatable {
    case unreadable
    case unsupportedVersion(Int)
    case duplicateID
    case invalidScope(name: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unreadable: "This is not a scopes file. A field is missing or has the wrong type."
        case .unsupportedVersion(let version): "Scopes file version \(version) is not supported. Use version 1."
        case .duplicateID: "Two scopes share the same id."
        case .invalidScope(let name, let reason): "Scope \"\(name)\" cannot be imported. \(reason)"
        }
    }
}

public struct ScopeStore: Sendable {
    struct File: Codable {
        var version = 1
        var scopes: [Scope]
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public init(appName: String) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        url = base.appendingPathComponent(appName).appendingPathComponent("scopes.json")
    }

    public func load() -> [Scope] {
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.scopes
    }

    public func save(_ scopes: [Scope]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(scopes).write(to: url, options: .atomic)
    }

    /// The saved file and an exported file are the same format.
    public func encode(_ scopes: [Scope]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(File(scopes: scopes))
    }

    /// Reads an import file. One bad scope refuses the whole file, so nothing unusable or unrestricted gets in.
    public func decode(_ data: Data, dialect: ScopeDialect) throws -> [Scope] {
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch {
            throw ScopeFileError.unreadable
        }
        guard file.version == 1 else { throw ScopeFileError.unsupportedVersion(file.version) }
        guard Set(file.scopes.map(\.id)).count == file.scopes.count else { throw ScopeFileError.duplicateID }
        for scope in file.scopes {
            do {
                _ = try scope.validated(for: dialect)
            } catch {
                throw ScopeFileError.invalidScope(name: scope.name, reason: error.localizedDescription)
            }
        }
        return file.scopes
    }

    /// Replaces every saved scope with the file's scopes, keeping a backup of the old file beside it.
    public func replace(with data: Data, dialect: ScopeDialect) throws -> [Scope] {
        let scopes = try decode(data, dialect: dialect)
        if FileManager.default.fileExists(atPath: url.path) {
            let backup = url.deletingLastPathComponent().appendingPathComponent("scopes-backup-\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: url, to: backup)
        }
        try save(scopes)
        return scopes
    }
}

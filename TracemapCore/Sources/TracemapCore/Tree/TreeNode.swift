import Foundation

public struct TreeNode: Identifiable, Sendable {
    /// Stable across refreshes, so zoom and selection survive new data.
    public let id: String
    public let name: String
    /// What this node is, for tooltips: "Namespace", "Service", and so on.
    public let kind: String
    /// Tile area. A group is the sum of its children.
    public let size: Double
    /// 0...1 for the active mode. A group takes its highest child. Nil means unknown, never "fine".
    public let score: Double?
    public let children: [TreeNode]
    /// Set on leaves only: the entity the inspector opens.
    public let entityID: String?
    /// Value text for the active mode (leaves) or a count (groups).
    public let detail: String
    /// What the tiles add up to: alert instances, services, and so on.
    public let count: Int
    public let warningCount: Int
    public let criticalCount: Int

    public var isLeaf: Bool { entityID != nil }

    public init(
        id: String, name: String, kind: String, size: Double, score: Double?, children: [TreeNode] = [],
        entityID: String? = nil, detail: String = "", count: Int = 1, warningCount: Int = 0, criticalCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.size = size
        self.score = score
        self.children = children
        self.entityID = entityID
        self.detail = detail
        self.count = count
        self.warningCount = warningCount
        self.criticalCount = criticalCount
    }

    public static func empty(_ name: String) -> TreeNode {
        TreeNode(id: "root", name: name, kind: "Scope", size: 0, score: nil, count: 0)
    }

    /// A group node. Children are sorted largest first, with the name breaking ties so the map does not shuffle.
    public static func group(id: String, name: String, kind: String, children: [TreeNode], noun: String) -> TreeNode {
        let sorted = children.sorted { $0.size != $1.size ? $0.size > $1.size : $0.name < $1.name }
        let count = sorted.reduce(0) { $0 + $1.count }
        return TreeNode(
            id: id, name: name, kind: kind,
            size: sorted.reduce(0) { $0 + $1.size },
            score: sorted.compactMap(\.score).max(),
            children: sorted,
            detail: Format.count(count, noun),
            count: count,
            warningCount: sorted.reduce(0) { $0 + $1.warningCount },
            criticalCount: sorted.reduce(0) { $0 + $1.criticalCount })
    }

    /// Nodes from this one down to `id`, both ends included.
    public func path(to id: String) -> [TreeNode]? {
        if self.id == id { return [self] }
        for child in children {
            if let rest = child.path(to: id) { return [self] + rest }
        }
        return nil
    }

    public func find(_ id: String) -> TreeNode? {
        path(to: id)?.last
    }

    public func leaf(forEntity entityID: String) -> TreeNode? {
        if self.entityID == entityID { return self }
        for child in children {
            if let found = child.leaf(forEntity: entityID) { return found }
        }
        return nil
    }

    public func leaves() -> [TreeNode] {
        isLeaf ? [self] : children.flatMap { $0.leaves() }
    }
}

/// Shared scoring helpers. Scores run 0...1, with 0.5 as the middle band and 1 as the top band.
public enum Score {
    /// Small entities keep this share of the largest tile, so they stay visible and clickable.
    public static let sizeFloor = 0.02

    public static func tileSize(_ value: Double, largest: Double) -> Double {
        largest <= 0 ? 1 : max(value, largest * sizeFloor)
    }

    /// Maps a value so `middle` lands on 0.5 and `top` on 1.
    public static func scaled(_ value: Double, middle: Double, top: Double) -> Double {
        let middle = max(middle, .leastNonzeroMagnitude)
        let top = max(top, middle * 1.0001)
        if value <= 0 { return 0 }
        if value < middle { return 0.5 * value / middle }
        if value < top { return 0.5 + 0.5 * (value - middle) / (top - middle) }
        return 1
    }

    /// Position of a value against the largest one, on a log scale. Used for descriptive modes such as volume.
    public static func relative(_ value: Double, largest: Double) -> Double {
        guard value > 0, largest > 0 else { return 0 }
        return min(1, log(1 + value) / log(1 + largest))
    }

    public static func isMiddle(_ score: Double?) -> Bool { (score ?? 0) >= 0.5 && (score ?? 0) < 1 }
    public static func isTop(_ score: Double?) -> Bool { (score ?? 0) >= 1 }
}

public enum Format {
    public static func percent(_ ratio: Double) -> String {
        if ratio > 0, ratio < 0.01 { return "<1%" }
        return "\(Int((ratio * 100).rounded()))%"
    }

    public static func count(_ value: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(number(Double(value))) \(value == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// Compact number such as `950`, `12.4k`, `3.1M`.
    public static func number(_ value: Double) -> String {
        let magnitude = abs(value)
        if magnitude < 1000 { return trimmed(value, digits: magnitude < 10 && value != value.rounded() ? 2 : (magnitude < 100 ? 1 : 0)) }
        if magnitude < 1_000_000 { return trimmed(value / 1000, digits: 1) + "k" }
        if magnitude < 1_000_000_000 { return trimmed(value / 1_000_000, digits: 1) + "M" }
        return trimmed(value / 1_000_000_000, digits: 1) + "B"
    }

    /// Short age such as `45s`, `12m`, `3h`, `5d`.
    public static func age(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }

    /// A span or request duration such as `840µs`, `12ms`, `1.4s`.
    public static func duration(_ seconds: Double) -> String {
        if seconds < 0.001 { return "\(Int((seconds * 1_000_000).rounded()))µs" }
        if seconds < 1 { return trimmed(seconds * 1000, digits: seconds < 0.01 ? 1 : 0) + "ms" }
        return trimmed(seconds, digits: seconds < 10 ? 2 : 1) + "s"
    }

    static func trimmed(_ value: Double, digits: Int) -> String {
        var text = String(format: "%.\(digits)f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }
}

import Foundation

/// Names accepted in completion, newest kept, in memory only.
public struct AcceptedNames: Sendable {
    static let limit = 1_000

    private struct Use: Sendable {
        var points: Double
        var at: Date
    }

    private var uses: [String: Use] = [:]

    public init() {}

    public var count: Int { uses.count }

    /// Counts the name an accepted item stands for; a snippet, a value or an alias stands for none.
    public mutating func record(_ item: CompletionItem, at date: Date) {
        switch item.kind {
        case .column, .table, .view, .routine, .function, .database, .dataType, .keyword: record(item.label, at: date)
        case .snippet, .alias, .value: break
        }
    }

    /// Counts `name`, the last part when it is qualified (`shop.orders`).
    mutating func record(_ name: String, at date: Date) {
        let key = (name.split(separator: ".").last.map(String.init) ?? "").lowercased()
        guard !key.isEmpty else { return }
        let earlier: Double = uses[key].map { (use: Use) -> Double in use.points * CompletionUsageBuilder.decay(from: use.at, to: date) } ?? 0
        uses[key] = Use(points: earlier + Double(CompletionUsageBuilder.pointsPerUse), at: date)
        if uses.count > Self.limit { dropOldest() }
    }

    /// Drops the older half, so that it happens once per `limit / 2` new names.
    private mutating func dropOldest() {
        let newest = uses.sorted { $0.value.at > $1.value.at }.prefix(Self.limit / 2)
        uses = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

    /// What each name counts at `now`.
    func counts(now: Date) -> [String: Int] {
        uses.compactMapValues { (use: Use) -> Int? in
            CompletionUsageBuilder.count(use.points * CompletionUsageBuilder.decay(from: use.at, to: now))
        }
    }
}

extension CompletionUsage {
    public func adding(_ accepted: AcceptedNames, now: Date) -> CompletionUsage {
        let added = accepted.counts(now: now)
        guard !added.isEmpty else { return self }
        return CompletionUsage(counts: counts.merging(added) { (left: Int, right: Int) -> Int in left + right })
    }
}

/// Counts how often names were used, from the query history and from what was accepted in completion.
public enum CompletionUsageBuilder {
    public static let maxStatements = 500
    /// What one use counts on the day it happens; half of it a week later.
    static let pointsPerUse = 16
    static let halfLife: TimeInterval = 7 * 86_400
    /// UTF-16 units read of each statement.
    static let maxStatementLength = 20_000
    static let maxNames = 20_000

    /// `history` newest first. Reads its latest `maxStatements` entries: not for the main actor.
    public static func usage(history: [QueryHistoryEntry], now: Date) -> CompletionUsage {
        var points: [String: Double] = [:]
        for entry in history.prefix(maxStatements) where entry.succeeded {
            let value: Double = Double(pointsPerUse) * decay(from: entry.executedAt, to: now)
            guard value >= 1 else { continue }
            for name in names(in: entry.sql) {
                if let earlier = points[name] {
                    points[name] = earlier + value
                } else if points.count < maxNames {
                    points[name] = value
                }
            }
        }
        return CompletionUsage(counts: points.compactMapValues(count))
    }

    /// Whole points; `nil` for less than one.
    static func count(_ points: Double) -> Int? {
        let count = Int(exactly: points.rounded(.down)) ?? 0
        return count > 0 ? count : nil
    }

    /// 1 now, 0.5 after a `halfLife`; a date in the future counts as now.
    static func decay(from date: Date, to now: Date) -> Double {
        let age = max(0, now.timeIntervalSince(date))
        return age.isFinite ? pow(0.5, age / halfLife) : 0
    }

    /// The names of one statement, lower-cased, each once.
    private static func names(in sql: String) -> Set<String> {
        let lexer = SQLLexer(String(decoding: sql.utf16.prefix(maxStatementLength), as: UTF16.self))
        var names = Set<String>()
        for token in lexer.tokens() {
            switch token.kind {
            case .identifier, .quotedIdentifier, .keyword: names.insert(lexer.identifierValue(of: token).lowercased())
            default: break
            }
        }
        return names
    }
}

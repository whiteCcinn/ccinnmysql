import Foundation

/// One question to the completion engine: a statement (or a whole script) and where the cursor is in it.
public struct CompletionRequest: Sendable, Equatable {
    public let text: String
    /// UTF-16 offset in `text`.
    public let cursor: Int
    /// 0: opened by typing. 1: asked for (⌃Space, a dot). 2: asked for again while the list is open, which widens the
    /// search to every loaded database.
    public let invocation: Int

    public init(text: String, cursor: Int, invocation: Int = 0) {
        self.text = text
        self.cursor = cursor
        self.invocation = invocation
    }
}

/// How the engine writes what it suggests. Values, so a request captures them once.
public struct CompletionOptions: Sendable {
    /// The letter case of completed keywords (and functions).
    public enum KeywordCase: String, Sendable, CaseIterable {
        /// As the statement writes its keywords before the cursor; as typed when there are none.
        case followStatement
        case upper
        case lower
    }

    /// When a completed column is written with its table's alias or name.
    public enum Qualification: String, Sendable, CaseIterable {
        /// Only when another table in scope has a column of that name.
        case whenAmbiguous
        case always
        case never
    }

    public var keywordCase: KeywordCase
    public var qualification: Qualification
    /// A table completed after FROM or JOIN gets a short alias (`order_items oi`).
    public var addsTableAliases: Bool
    /// How the session lexes SQL (NO_BACKSLASH_ESCAPES, ANSI_QUOTES).
    public var lexingMode: SQLLexingMode
    public var usage: CompletionUsage

    public init(keywordCase: KeywordCase = .followStatement, qualification: Qualification = .whenAmbiguous,
                addsTableAliases: Bool = false, lexingMode: SQLLexingMode = .standard, usage: CompletionUsage = .none) {
        self.keywordCase = keywordCase
        self.qualification = qualification
        self.addsTableAliases = addsTableAliases
        self.lexingMode = lexingMode
        self.usage = usage
    }
}

/// How often each name was used lately, to order suggestions that match equally well. Immutable.
public struct CompletionUsage: Sendable, Equatable {
    public static let none = CompletionUsage(counts: [:])

    /// Lower-cased names (table, column, function, keyword) and how often they were used; recent uses count more.
    public let counts: [String: Int]

    public init(counts: [String: Int]) {
        self.counts = counts
    }

    /// 0 for a name never used.
    public func weight(of name: String) -> Int { counts.isEmpty ? 0 : counts[name.lowercased()] ?? 0 }
}

/// How two tables join: `from(fromColumns)` refers to `to(toColumns)`, column by column.
public struct SchemaRelationship: Sendable, Hashable {
    public let from: TableKey
    public let fromColumns: [String]
    public let to: TableKey
    public let toColumns: [String]
    /// 0–100. Declared foreign keys are 100; the knowledge base's relationships keep their confidence.
    public let confidence: Int

    public init(from: TableKey, fromColumns: [String], to: TableKey, toColumns: [String], confidence: Int) {
        self.from = from
        self.fromColumns = fromColumns
        self.to = to
        self.toColumns = toColumns
        self.confidence = confidence
    }
}

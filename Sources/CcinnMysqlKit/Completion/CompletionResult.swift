import Foundation
import MySQLKit

/// One suggestion. Accepting it, the editor
/// 1. replaces the result's `replacementRange` with `insertText`, which is final: names are quoted and qualified,
///    keywords and functions have their letter case, nothing is added or removed by `kind`;
/// 2. puts the caret at `caretOffset` in it (its end when `nil`);
/// 3. with `trailingSpace`, makes sure a space follows: moves the caret past the space or tab that follows already, or
///    else types one, at a line's end too;
/// 4. with `continues`, asks the engine again at the caret as if its last character, the space or the dot, had just been
///    typed: after `FROM ` and `shop.` the list for the next name shows at once, after `WHERE ` as its `autoOpen` says.
public struct CompletionItem: Sendable, Hashable, Identifiable {
    /// In the order equal matches are listed.
    public enum Kind: Int, Sendable, Hashable {
        /// Several names at once: a join with its condition, every column of an INSERT.
        case snippet
        case column, alias, table, view, routine, database, function, value, dataType, keyword

        /// Names may stand in back-quotes; the others never do.
        var isName: Bool {
            switch self {
            case .column, .alias, .table, .view, .routine, .database: true
            case .snippet, .function, .value, .dataType, .keyword: false
            }
        }
    }

    public let kind: Kind
    /// What is listed and matched against the typed letters. Keywords and functions show the letter case they go in with.
    public let label: String
    /// The text to insert, final. A function's has its parentheses (`COUNT()`), unless `(` follows the replaced name; a
    /// database where a table must follow has its dot (`shop.`).
    public let insertText: String
    /// Secondary text: column type and table, function signature, object kind.
    public let detail: String?
    /// One more line for the selected item: a column's or table's comment, what a function does.
    public let documentation: String?
    /// How well the item fits its position, whatever was typed: higher first among equal matches.
    public let relevance: Int
    /// Where the caret goes in `insertText` (UTF-16, 0 … its length), its end when `nil`: between a function's parentheses.
    public let caretOffset: Int?
    /// Accepting the item leads straight to the next name (`FROM `, `shop.`): the editor asks again, after the trailing
    /// space if there is one.
    public let continues: Bool
    /// The word that comes next needs a space (`FROM`, `AND`): the editor adds it unless a space or tab follows. Never
    /// with `caretOffset`.
    public let trailingSpace: Bool
    /// The parts of `label` (UTF-16) that the typed letters matched, to highlight; set by ranking.
    public var matchedRanges: [Range<Int>] = []

    public init(kind: Kind, label: String, insertText: String, detail: String?, documentation: String? = nil, relevance: Int = 0,
                caretOffset: Int? = nil, continues: Bool = false, trailingSpace: Bool = false) {
        self.kind = kind
        self.label = label
        self.insertText = insertText
        self.detail = detail
        self.documentation = documentation
        self.relevance = relevance
        self.caretOffset = caretOffset
        self.continues = continues
        self.trailingSpace = trailingSpace
    }

    public var id: String { "\(kind.rawValue)\u{1F}\(label)\u{1F}\(detail ?? "")" }
}

/// Whether a list opens before anything is typed.
public enum CompletionAutoOpen: Sendable, Equatable {
    /// Only once a letter is typed, or when asked for.
    case whenTyping
    /// At once, with nothing selected: Return still breaks the line, Tab and the arrow keys enter the list.
    case softly
    /// At once, the first item selected: only a table, routine or database name can follow.
    case immediately
}

/// The suggestions for the name at the cursor, and every candidate for its position, so the editor can follow the
/// keys typed in that name without asking again (`narrowed(in:cursor:)`).
public struct CompletionResult: Sendable {
    /// UTF-16 range of the whole name at the cursor (back-quotes included), which the chosen item replaces.
    public let replacementRange: Range<Int>
    /// The part of the name before the cursor, without its back-quote.
    public let prefix: String
    public let items: [CompletionItem]
    /// Tables referenced by the statement whose columns are not in the snapshot yet; the app loads
    /// them and asks again.
    public let missingColumns: [TableKey]
    /// Databases whose object lists are needed but not loaded yet.
    public let missingDatabases: [String]
    /// Whether the editor may offer the list before anything is typed.
    public let autoOpen: CompletionAutoOpen
    /// The cursor is where a table, routine or database name must follow (`FROM `, `JOIN `, `CALL `, `USE `, …).
    public var expectsObjectName: Bool { autoOpen == .immediately }
    /// The name is back-quoted; items go in back-quoted.
    public let isQuoted: Bool
    /// Digits may start a name here (after `FROM`, after a dot); elsewhere `20` is a number and matches nothing.
    let allowsNumericName: Bool
    let pool: CompletionPool
    /// How the session reads the text.
    let mode: SQLLexingMode
    /// What the engine found to be no name here, reading the text with the quote closed: the pool is of the text read with
    /// the quote open, which may be another statement.
    let refused: Set<CompletionNames.Question>

    public init(replacementRange: Range<Int>, prefix: String, items: [CompletionItem], missingColumns: [TableKey] = [],
                missingDatabases: [String] = [], autoOpen: CompletionAutoOpen = .whenTyping, isQuoted: Bool = false) {
        self.init(replacementRange: replacementRange, prefix: prefix, items: items, missingColumns: missingColumns,
                  missingDatabases: missingDatabases, autoOpen: autoOpen, isQuoted: isQuoted,
                  allowsNumericName: autoOpen == .immediately,
                  pool: CompletionPool(isQuoted ? items.map(CompletionRanking.backQuoted) : items))
    }

    init(replacementRange: Range<Int>, prefix: String, items: [CompletionItem], missingColumns: [TableKey],
         missingDatabases: [String], autoOpen: CompletionAutoOpen, isQuoted: Bool, allowsNumericName: Bool, pool: CompletionPool,
         mode: SQLLexingMode = .standard, refused: Set<CompletionNames.Question> = []) {
        self.replacementRange = replacementRange
        self.prefix = prefix
        self.items = items
        self.missingColumns = missingColumns
        self.missingDatabases = missingDatabases
        self.autoOpen = autoOpen
        self.isQuoted = isQuoted
        self.allowsNumericName = allowsNumericName
        self.pool = pool
        self.mode = mode
        self.refused = refused
    }

    /// This result for a text with `offset` more UTF-16 units before the text it was computed for (the editor sends
    /// the engine one statement of the script).
    public func shifted(by offset: Int) -> CompletionResult {
        guard offset != 0 else { return self }
        return CompletionResult(replacementRange: (replacementRange.lowerBound + offset)..<(replacementRange.upperBound + offset),
                                prefix: prefix, items: items, missingColumns: missingColumns, missingDatabases: missingDatabases,
                                autoOpen: autoOpen, isQuoted: isQuoted, allowsNumericName: allowsNumericName,
                                pool: pool, mode: mode, refused: refused)
    }

    public var needsMoreSchema: Bool { !missingColumns.isEmpty || !missingDatabases.isEmpty }

    public static func empty(at cursor: Int) -> CompletionResult {
        CompletionResult(replacementRange: cursor..<cursor, prefix: "", items: [])
    }

    /// This position's suggestions for `text` with the cursor at `cursor`, while the name being completed still starts
    /// where this result's does: the cursor is in it, and everything typed before the cursor belongs to it. `nil` once
    /// it does not (Backspace past its start, a space, a dot, a back-quote typed into a plain name). The caller makes
    /// sure nothing before the name changed. O(candidates), no lexing.
    public func narrowed(in text: NSString, cursor: Int, limit: Int = CompletionEngine.defaultLimit) -> CompletionResult? {
        let start = replacementRange.lowerBound
        let length = text.length
        guard start <= cursor, cursor <= length else { return nil }
        // The engine takes `"` for a quote only under ANSI_QUOTES.
        if isQuoted {
            guard cursor > start, text.character(at: start) == Self.backQuote || text.character(at: start) == Self.doubleQuote else { return nil }
        }
        let nameStart = isQuoted ? start + 1 : start
        for index in nameStart..<cursor {
            let unit = text.character(at: index)
            let belongs = isQuoted ? !Self.endsQuotedName(unit, text.character(at: start)) : SQLLexer.isIdentifierPart(unit)
            guard belongs else { return nil }
        }
        let names = CompletionNames(text)
        let end: Int
        if isQuoted {
            guard let name = names.quotedName(openedAt: start, cursor: cursor, mode: mode, answer: { !refused.contains($0) && pool.answers($0) })
            else { return nil }
            end = name.end
        } else {
            end = names.endOfPlainName(openedAt: start, cursor: cursor)
        }
        let prefix = text.substring(with: NSRange(location: nameStart, length: cursor - nameStart))
        let items = !isQuoted && !allowsNumericName && Self.isNumber(prefix)
            ? [] : CompletionRanking.rank(pool, prefix: prefix, limit: limit, quoted: isQuoted,
                                                  separated: end <= nameStart && names.continuesName(at: end))
        return CompletionResult(replacementRange: start..<end, prefix: prefix, items: items,
                                missingColumns: missingColumns, missingDatabases: missingDatabases,
                                autoOpen: autoOpen, isQuoted: isQuoted, allowsNumericName: allowsNumericName,
                                pool: pool, mode: mode, refused: refused)
    }

    /// `20`, `0x1F`: the server reads it as a number, not a name (`1abc` is a name).
    private static func isNumber(_ typed: String) -> Bool {
        guard let first = typed.utf16.first, SQLLexer.isDigit(first) else { return false }
        let tokens = SQLLexer(typed).tokens()
        return tokens.count != 1 || tokens[0].kind != .identifier
    }

    /// Where the name ending at `cursor` starts: its letters and digits, and an opening back-quote right before them.
    public static func nameStart(in text: NSString, before cursor: Int) -> Int {
        var start = max(0, min(cursor, text.length))
        while start > 0, SQLLexer.isIdentifierPart(text.character(at: start - 1)) { start -= 1 }
        if start > 0, text.character(at: start - 1) == backQuote { start -= 1 }
        return start
    }

    private static let backQuote: unichar = 0x60
    private static let doubleQuote: unichar = 0x22

    private static func endsQuotedName(_ unit: unichar, _ quote: unichar) -> Bool { unit == quote || unit == 0x0A || unit == 0x0D }
}

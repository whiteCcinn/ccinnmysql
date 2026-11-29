import Foundation
import MySQLKit

/// Context-aware SQL completion (design D1–D3): parse the statement's outline, locate the cursor in the grammar, collect
/// what that position allows, rank it against what is typed. Pure and synchronous; linear in the statement.
public enum CompletionEngine {
    public static let defaultLimit = 200

    /// The name being completed: the token at the cursor, or an empty name at the cursor.
    struct NameAtCursor {
        var replacementRange: Range<Int>
        var prefix: String
        var isQuoted: Bool
        /// All digits (`2024`): a name only where a name must follow, a number elsewhere.
        var isNumber: Bool
    }

    public static func complete(text: String, cursor: Int, schema: SchemaSnapshot, limit: Int = defaultLimit) -> CompletionResult {
        complete(CompletionRequest(text: text, cursor: cursor), schema: schema, limit: limit)
    }

    public static func complete(_ request: CompletionRequest, schema: SchemaSnapshot, options: CompletionOptions = CompletionOptions(),
                                limit: Int = defaultLimit) -> CompletionResult {
        let reading = Reading(request, options.lexingMode)
        let (lexer, cursor) = (reading.lexer, reading.cursor)
        let tokens = statementTokens(around: cursor, lexer)
        guard !isInsideText(cursor, tokens, lexer), var name = nameAtCursor(tokens: tokens, cursor: cursor, lexer: lexer) else {
            return .empty(at: cursor)
        }
        if let quote = reading.openQuote, name.replacementRange.lowerBound == quote + 1 {
            name.replacementRange = quote..<name.replacementRange.upperBound
            name.isQuoted = true
            name.isNumber = false
        }
        let significant = tokens.filter { $0.kind != .comment }
        let outline = SQLOutline.parse(tokens: significant, lexer: lexer)
        let position = CompletionPosition.locate(tokens: significant, lexer: lexer, cursor: name.replacementRange.lowerBound, outline: outline)
        let context = CompletionContext(schema: schema, options: options, invocation: request.invocation, lexer: lexer, tokens: significant,
                                        outline: outline, position: position, replacementRange: name.replacementRange, isQuoted: name.isQuoted)
        let candidates = CandidateCollector.collect(context)
        let allowsNumericName = candidates.autoOpen == .immediately || position.isMember
        if name.isNumber, !allowsNumericName { return .empty(at: cursor) }
        let pool = CompletionPool(parts: candidates.parts, usage: options.usage)
        let separated = name.replacementRange.isEmpty && CompletionNames(lexer.units).continuesName(at: cursor)
        return CompletionResult(replacementRange: name.replacementRange, prefix: name.prefix,
                                items: CompletionRanking.rank(pool, prefix: name.prefix, limit: limit, quoted: name.isQuoted, separated: separated),
                                missingColumns: candidates.missingColumns, missingDatabases: candidates.missingDatabases,
                                autoOpen: candidates.autoOpen, isQuoted: name.isQuoted, allowsNumericName: allowsNumericName, pool: pool)
    }

    /// The text of a request as tokens. A quote without a closing one would swallow everything up to the next name's quote:
    /// the one open at the cursor is read as a blank, so the rest of the statement stays what it is.
    private struct Reading {
        let cursor: Int
        private(set) var lexer: SQLLexer
        /// Where the quote open at the cursor stands.
        private(set) var openQuote: Int?

        /// As many stray quotes are looked past.
        private static let maxOpenQuotes = 8

        init(_ request: CompletionRequest, _ mode: SQLLexingMode) {
            lexer = SQLLexer(request.text, mode: mode)
            cursor = max(0, min(request.cursor, lexer.units.count))
            for _ in 0..<Self.maxOpenQuotes {
                guard let quote = strayQuote() else { return }
                var units = lexer.units
                units[quote] = 0x20
                lexer = SQLLexer(String(decoding: units, as: UTF16.self), mode: mode)
                openQuote = quote
            }
        }

        private func strayQuote() -> Int? {
            let around = lexer.tokens().last { $0.range.lowerBound < cursor && cursor <= $0.range.upperBound }
            guard let around, around.kind == .quotedIdentifier, lexer.units.indices.contains(around.range.lowerBound),
                  !CompletionNames(lexer.units).isClosed(openedAt: around.range.lowerBound) else { return nil }
            return around.range.lowerBound
        }
    }

    /// The tokens of the statement the cursor is in, without its `;`.
    private static func statementTokens(around cursor: Int, _ lexer: SQLLexer) -> [SQLToken] {
        let tokens = lexer.tokens()
        func isSemicolon(_ token: SQLToken) -> Bool { token.kind == .punctuation && lexer.units[token.range.lowerBound] == 0x3B }
        let start = tokens.last { isSemicolon($0) && $0.range.upperBound <= cursor }?.range.upperBound ?? 0
        let end = tokens.first { isSemicolon($0) && $0.range.lowerBound >= cursor }?.range.lowerBound ?? lexer.units.count
        return tokens.filter { $0.range.lowerBound >= start && $0.range.upperBound <= end }
    }

    /// Nothing is completed inside strings and comments.
    private static func isInsideText(_ cursor: Int, _ tokens: [SQLToken], _ lexer: SQLLexer) -> Bool {
        if let enclosing = tokens.first(where: { $0.range.lowerBound < cursor && cursor < $0.range.upperBound }) {
            switch enclosing.kind {
            case .string, .comment, .executableComment: return true
            case .keyword, .identifier, .quotedIdentifier, .number, .operator, .punctuation, .variable: break
            }
        }
        guard let ending = tokens.last(where: { $0.range.upperBound == cursor }) else { return false }
        switch ending.kind {
        case .comment: return lexer.isLineComment(ending) || lexer.isUnterminated(ending)
        case .executableComment: return lexer.isUnterminated(ending)
        case .string: return lexer.isUnterminated(ending)
        case .keyword, .identifier, .quotedIdentifier, .number, .operator, .punctuation, .variable: return false
        }
    }

    /// The name token the cursor is in or just after (whole token replaced, the part before the cursor matched), an
    /// empty name at the cursor when there is none, `nil` where no name can be typed (`1.5|`, `@var|`).
    static func nameAtCursor(tokens: [SQLToken], cursor: Int, lexer: SQLLexer) -> NameAtCursor? {
        guard let token = tokens.last(where: { $0.range.lowerBound < cursor && cursor <= $0.range.upperBound && $0.kind != .comment })
        else { return NameAtCursor(replacementRange: cursor..<cursor, prefix: "", isQuoted: false, isNumber: false) }
        let start = token.range.lowerBound
        switch token.kind {
        case .identifier, .keyword:
            return NameAtCursor(replacementRange: token.range, prefix: lexer.text(in: start..<cursor), isQuoted: false, isNumber: false)
        case .quotedIdentifier:
            let raw = lexer.text(in: (start + 1)..<cursor)
            let quote = lexer.units[start]
            // Right after the closing back-quote, the prefix is the whole (unescaped) name.
            let prefix = cursor == token.range.upperBound && isTerminated(token, lexer: lexer) && cursor - start >= 2
                ? lexer.identifierValue(of: token)
                : raw.replacingOccurrences(of: String(repeating: String(decoding: [quote], as: UTF16.self), count: 2),
                                           with: String(decoding: [quote], as: UTF16.self))
            return NameAtCursor(replacementRange: token.range, prefix: prefix, isQuoted: true, isNumber: false)
        case .number where lexer.units[token.range].allSatisfy(SQLLexer.isDigit):
            return NameAtCursor(replacementRange: token.range, prefix: lexer.text(in: start..<cursor), isQuoted: false, isNumber: true)
        case .number, .variable:
            return nil
        case .punctuation, .operator, .string, .comment, .executableComment:
            return NameAtCursor(replacementRange: cursor..<cursor, prefix: "", isQuoted: false, isNumber: false)
        }
    }

    static func isTerminated(_ token: SQLToken, lexer: SQLLexer) -> Bool {
        guard token.range.count >= 2 else { return false }
        return lexer.units[token.range.upperBound - 1] == lexer.units[token.range.lowerBound]
    }

    static func isName(_ token: SQLToken) -> Bool {
        token.kind == .identifier || token.kind == .quotedIdentifier || token.kind == .keyword
    }

    /// Back-quotes identifiers that are reserved words or contain unusual characters.
    public static func quoteIfNeeded(_ name: String) -> String {
        let simple = name.utf16.enumerated().allSatisfy { offset, unit in
            offset == 0 ? SQLLexer.isIdentifierStart(unit) && unit < 0x80 : SQLLexer.isIdentifierPart(unit) && unit < 0x80
        }
        if simple, !wordsToQuote.contains(name.uppercased()) { return name }
        return SQLText.quoteIdentifier(name)
    }

    /// Words a server reserves (OFFSET: MariaDB), and words the reader takes for a clause, or for a modifier of SELECT
    /// (SQL_CACHE), where a name may stand.
    private static let wordsToQuote: Set<String> = SQLKeywords.reserved.union(CompletionKeywords.endsName)
        .union(CompletionKeywords.selectModifierWords).union(["OFFSET"])
}

private extension CompletionPosition {
    /// After a dot any name may start with digits.
    var isMember: Bool {
        if case .member = slot { return true }
        return false
    }
}

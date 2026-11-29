import Foundation

/// The letter case of completed keywords and functions: the statement's own, or the one chosen in the settings.
struct CompletionLetterCase: Sendable, Equatable {
    enum Style: Sendable, Equatable {
        case upper, lower
        /// Nothing in the statement says: lower when what is typed is.
        case asTyped

        func isLower(typed: String) -> Bool {
            switch self {
            case .upper: false
            case .lower: true
            case .asTyped: CompletionLetterCase.isLower(typed)
            }
        }
    }

    let keywords: Style
    let functions: Style
    /// Nobody chose a letter case: a keyword typed in full stays as it was typed.
    private let keepsTyped: Bool

    init(of context: CompletionContext) {
        keepsTyped = context.options.keywordCase == .followStatement
        switch context.options.keywordCase {
        case .upper: (keywords, functions) = (.upper, .upper)
        case .lower: (keywords, functions) = (.lower, .lower)
        case .followStatement:
            let keywords = Self.lastKeyword(before: context.cursor, in: context)
            self.keywords = keywords
            functions = Self.nearestCall(to: context.cursor, in: context) ?? keywords
        }
    }

    /// An upper-case keyword or phrase as the statement writes keywords, `typed` so far.
    func keyword(_ phrase: String, typed: String = "") -> String {
        if keepsTyped, Self.isWhole(typed, phrase) { return typed }
        return keywords.isLower(typed: typed) ? phrase.lowercased() : phrase
    }

    /// Keywords are ASCII: what only lower-cases to one (`K`, the Kelvin sign) has more bytes.
    private static func isWhole(_ typed: String, _ phrase: String) -> Bool {
        typed.utf8.count == phrase.utf8.count && typed.lowercased() == phrase.lowercased()
    }

    /// Only reserved words tell: `status` or `date` may be a column.
    private static func lastKeyword(before cursor: Int, in context: CompletionContext) -> Style {
        var index = context.tokenIndex(at: cursor)
        while index > 0 {
            index -= 1
            let token = context.tokens[index]
            guard token.range.upperBound <= cursor, let word = context.word(of: token), SQLKeywords.reserved.contains(word) else { continue }
            // `t.order`: a name.
            if index > 0, context.isPunctuation(context.tokens[index - 1], 0x2E) { continue }
            return isLower(context.lexer.text(of: token)) ? .lower : .upper
        }
        return .asTyped
    }

    /// The last call of a built-in function before the cursor, the first after it otherwise.
    private static func nearestCall(to cursor: Int, in context: CompletionContext) -> Style? {
        let start = context.tokenIndex(at: cursor)
        for index in stride(from: min(start, context.tokens.count) - 1, through: 0, by: -1) {
            if let style = call(at: index, in: context) { return style }
        }
        for index in start..<max(start, context.tokens.count) {
            if let style = call(at: index, in: context) { return style }
        }
        return nil
    }

    private static func call(at index: Int, in context: CompletionContext) -> Style? {
        guard context.tokens.indices.contains(index + 1), context.isPunctuation(context.tokens[index + 1], 0x28) else { return nil }
        let token = context.tokens[index]
        guard token.kind == .identifier || token.kind == .keyword, token.range.lowerBound != context.cursor else { return nil }
        let name = context.lexer.text(of: token)
        guard SQLFunctions.names.contains(name.uppercased()) else { return nil }
        return isLower(name) ? .lower : .upper
    }

    /// Letters, none of them upper-case.
    static func isLower(_ text: String) -> Bool {
        text.contains { $0.isLetter } && !text.contains { $0.isUppercase }
    }
}

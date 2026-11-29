import Foundation

/// What an item of a SELECT list is in the GROUP BY of its query: only what the server reads there as what it is in the list.
enum GroupingItem: Equatable {
    case column(path: [String])
    case alias(String)
    /// The expression as written, without comments.
    case expression(String)
    /// Aggregates and constants: grouping needs none of them. (A number would be a position.)
    case needless
    /// It cannot be grouped by, or not by writing it again: `*`, window functions, subqueries, variables, placeholders, code
    /// only some servers run, and what is too long to repeat.
    case none

    /// As much of an expression as is repeated.
    private static let maxLength = 120

    /// `isColumn`: the server finds a column of that name before it looks for an alias.
    init(_ output: SQLOutline.Output, in context: CompletionContext, isColumn: (String) -> Bool) {
        switch output.value {
        case .star:
            self = .none
        case let .column(path):
            self = path.allSatisfy { !$0.isEmpty } && !path.isEmpty ? .column(path: path) : .none
        case .expression(hasAggregate: true):
            self = .needless
        case .expression:
            let tokens = Self.expression(of: output, in: context)
            let traits = Traits(tokens, context)
            if traits.isWindowed || traits.isConditional || tokens.isEmpty {
                self = .none
            } else if traits.isConstant {
                self = .needless
            } else if let alias = output.alias, !alias.isEmpty, !isColumn(alias) {
                self = .alias(alias)
            } else if traits.isRepeatable, let text = Self.text(of: tokens, context) {
                self = .expression(text)
            } else {
                self = .none
            }
        }
    }

    /// The tokens of an output without its alias.
    private static func expression(of output: SQLOutline.Output, in context: CompletionContext) -> ArraySlice<SQLToken> {
        let start = context.tokenIndex(at: output.range.lowerBound)
        var end = start
        while end < context.tokens.count, context.tokens[end].range.upperBound <= output.range.upperBound { end += 1 }
        var tokens = context.tokens[start..<end]
        guard output.alias != nil, tokens.count > 1 else { return tokens }
        tokens.removeLast()
        if tokens.count > 1, let last = tokens.last, context.word(of: last) == "AS" { tokens.removeLast() }
        return tokens
    }

    /// As written, with one space for whatever stands between two tokens, comments included.
    private static func text(of tokens: ArraySlice<SQLToken>, _ context: CompletionContext) -> String? {
        guard let first = tokens.first, let last = tokens.last, last.range.upperBound - first.range.lowerBound <= maxLength * 4 else { return nil }
        var text = ""
        var end = first.range.lowerBound
        for token in tokens {
            if token.range.lowerBound > end { text += " " }
            text += context.lexer.text(of: token)
            end = token.range.upperBound
        }
        return text.utf16.count <= maxLength ? text : nil
    }

    private struct Traits {
        /// `… OVER w`: computed after grouping.
        var isWindowed = false
        /// `/*! … */`.
        var isConditional = false
        /// No column, call, variable or query: the same for every row.
        var isConstant = true
        /// Means the same written twice.
        var isRepeatable = true

        private static let literals: Set<String> = ["NULL", "TRUE", "FALSE", "\\N"]
        private static let queries: Set<String> = ["SELECT", "VALUES", "TABLE", "WITH"]

        init(_ tokens: ArraySlice<SQLToken>, _ context: CompletionContext) {
            for token in tokens {
                switch token.kind {
                case .number, .string, .punctuation, .comment: break
                case .executableComment: isConditional = true
                case .quotedIdentifier: isConstant = false
                case .variable: (isConstant, isRepeatable) = (false, false)
                case .operator:
                    let text = context.lexer.text(of: token)
                    if text.contains("?") || text.contains(":") { (isConstant, isRepeatable) = (false, false) }
                case .identifier, .keyword:
                    let word = context.lexer.text(of: token).uppercased()
                    if word == "OVER" { isWindowed = true }
                    if Self.queries.contains(word) { isRepeatable = false }
                    if !Self.literals.contains(word) { isConstant = false }
                }
            }
        }
    }
}

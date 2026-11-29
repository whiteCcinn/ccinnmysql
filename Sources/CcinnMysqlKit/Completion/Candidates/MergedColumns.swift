import Foundation

/// The columns that `USING (…)` and `NATURAL` joins merge into one: named without a qualifier they are not ambiguous,
/// and they are listed once.
struct MergedColumns: Sendable {
    /// Per source (by its place among the block's sources), the lower-cased columns that an earlier source also has.
    private var hidden: [Int: Set<String>] = [:]

    static let none = MergedColumns()

    private init() {}

    init(of sources: [ScopeSource], in context: CompletionContext) {
        var natural = Set<Int>()
        for (index, source) in sources.enumerated() where source.level == 0 && source.outline.isJoined {
            let names = Self.usingColumns(after: source.outline, in: context)
            if !names.isEmpty {
                hidden[index] = Set(names.map { $0.lowercased() })
            } else if Self.isNatural(source.outline, in: context) {
                natural.insert(index)
            }
        }
        guard !natural.isEmpty else { return }
        var earlier = Set<String>()
        for (index, source) in sources.enumerated() where source.level == 0 {
            let keys = source.columns.list.map(\.key)
            if natural.contains(index) { hidden[index] = Set(keys.filter(earlier.contains)) }
            earlier.formUnion(keys)
        }
    }

    /// Column `key` of source `index` is the same as an earlier source's.
    func hides(_ key: String, ofSource index: Int) -> Bool { hidden[index]?.contains(key) ?? false }

    func keysHidden(ofSource index: Int) -> Set<String> { hidden[index] ?? [] }

    /// Words that end the join of a source without `USING`.
    private static let joinEnds: Set<String> = ["ON", "JOIN", "STRAIGHT_JOIN", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "UNION", "WINDOW", "SET"]

    /// `USING (a, b)` after `source`.
    private static func usingColumns(after source: SQLOutline.Source, in context: CompletionContext) -> [String] {
        var depth = 0
        var index = context.tokenIndex(at: source.range.upperBound)
        while index < context.tokens.count {
            let token = context.tokens[index]
            index += 1
            if context.isPunctuation(token, 0x28) {
                depth += 1
            } else if context.isPunctuation(token, 0x29) {
                depth -= 1
                if depth < 0 { return [] }
            } else if depth == 0 {
                if context.isPunctuation(token, 0x2C) { return [] }
                let word = context.word(of: token)
                if word == "USING" { return names(inParenthesesAt: index, context) }
                if let word, joinEnds.contains(word) { return [] }
            }
        }
        return []
    }

    private static func names(inParenthesesAt start: Int, _ context: CompletionContext) -> [String] {
        guard start < context.tokens.count, context.isPunctuation(context.tokens[start], 0x28) else { return [] }
        var names: [String] = []
        for token in context.tokens[(start + 1)...] {
            if context.isPunctuation(token, 0x29) { break }
            switch token.kind {
            case .identifier, .quotedIdentifier, .keyword: names.append(context.lexer.identifierValue(of: token))
            default: break
            }
        }
        return names
    }

    /// Words between `NATURAL` or `CROSS` and the table.
    static let joinWords: Set<String> = ["JOIN", "INNER", "LEFT", "RIGHT", "OUTER", "FULL"]

    private static func isNatural(_ source: SQLOutline.Source, in context: CompletionContext) -> Bool {
        var index = context.tokenIndex(at: source.range.lowerBound) - 1
        while index >= 0, let word = context.word(of: context.tokens[index]) {
            if word == "NATURAL" { return true }
            guard joinWords.contains(word) else { return false }
            index -= 1
        }
        return false
    }
}

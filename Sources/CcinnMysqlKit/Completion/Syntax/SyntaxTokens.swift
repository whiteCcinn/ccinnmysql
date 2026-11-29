import Foundation

/// One statement's significant tokens, with the words its grammar turns on decoded once. Every lookup is in bounds:
/// past either end there is an empty word and no name.
struct SyntaxTokens: Sendable {
    let lexer: SQLLexer
    let tokens: [SQLToken]
    /// Unquoted words in upper case, punctuation and operators as written; empty for literals and quoted names.
    let words: [String]

    /// The tokens that end by `limit`. The one at `typedName` is a name, whatever it spells.
    init(_ tokens: [SQLToken], lexer: SQLLexer, endingBy limit: Int = .max, typedName: Range<Int>? = nil) {
        self.lexer = lexer
        self.tokens = tokens.prefix { $0.range.upperBound <= limit }.filter { $0.kind != .comment && $0.kind != .executableComment }
        let typed = typedName.flatMap { $0.isEmpty ? nil : $0 }
        words = self.tokens.map { (token: SQLToken) -> String in token.range == typed ? "" : Self.word(of: token, lexer) }
    }

    var count: Int { tokens.count }

    private static func word(of token: SQLToken, _ lexer: SQLLexer) -> String {
        switch token.kind {
        case .keyword, .identifier, .punctuation, .operator:
            let lower = max(0, min(token.range.lowerBound, lexer.units.count))
            let upper = max(lower, min(token.range.upperBound, lexer.units.count))
            return upper - lower <= CompletionKeywords.longestWord ? asciiUppercased(lexer.units[lower..<upper]) : ""
        case .quotedIdentifier, .string, .number, .comment, .executableComment, .variable:
            return ""
        }
    }

    /// As `SQLLexer.asciiUppercased`, without an array on the heap for every word of a long statement.
    private static func asciiUppercased(_ units: ArraySlice<UInt16>) -> String {
        var isASCII = true
        let upper = String(unsafeUninitializedCapacity: units.count) { (buffer: UnsafeMutableBufferPointer<UInt8>) -> Int in
            var count = 0
            for unit in units {
                guard unit < 0x80 else {
                    isASCII = false
                    return 0
                }
                buffer[count] = UInt8(truncatingIfNeeded: unit >= 0x61 && unit <= 0x7A ? unit - 0x20 : unit)
                count += 1
            }
            return count
        }
        return isASCII ? upper : ""
    }

    func word(at index: Int) -> String {
        words.indices.contains(index) ? words[index] : ""
    }

    func kind(at index: Int) -> SQLToken.Kind? {
        tokens.indices.contains(index) ? tokens[index].kind : nil
    }

    /// Where the token at `index` starts; the end of the text past the last one.
    func start(of index: Int) -> Int {
        tokens.indices.contains(index) ? tokens[index].range.lowerBound : lexer.units.count
    }

    /// Where the token at `index` ends; 0 before the first one.
    func end(of index: Int) -> Int {
        guard !tokens.isEmpty, index >= 0 else { return 0 }
        return tokens[min(index, tokens.count - 1)].range.upperBound
    }

    func isLast(_ index: Int) -> Bool { index + 1 >= tokens.count }

    func isString(at index: Int) -> Bool { kind(at: index) == .string }

    /// A quoted name, or a word that may be a name. A reserved word before a dot that touches it is meant as a name.
    func isName(at index: Int) -> Bool {
        switch kind(at: index) {
        case .quotedIdentifier: true
        case .identifier, .keyword:
            !CompletionKeywords.endsName.contains(words[index]) || (word(at: index + 1) == "." && touch(index, index + 1))
        default: false
        }
    }

    /// A name that may be an alias without AS before it.
    func isAlias(at index: Int) -> Bool {
        switch kind(at: index) {
        case .quotedIdentifier: true
        case .identifier, .keyword: !CompletionKeywords.endsAlias.contains(words[index])
        default: false
        }
    }

    /// A name right after AS.
    func isAliasAfterAs(at index: Int) -> Bool {
        switch kind(at: index) {
        case .quotedIdentifier: true
        case .identifier, .keyword: !CompletionKeywords.endsName.contains(words[index])
        default: false
        }
    }

    /// A name right after a dot: any word that touches it, or a name after a gap.
    func isMember(at index: Int) -> Bool {
        switch kind(at: index) {
        case .quotedIdentifier: true
        case .identifier, .keyword: touch(index - 1, index) || !CompletionKeywords.endsName.contains(words[index])
        default: false
        }
    }

    func touch(_ left: Int, _ right: Int) -> Bool {
        guard tokens.indices.contains(left), tokens.indices.contains(right) else { return false }
        return tokens[left].range.upperBound == tokens[right].range.lowerBound
    }

    /// The value of a name, or of a string used as one.
    func name(at index: Int) -> String {
        guard tokens.indices.contains(index) else { return "" }
        let token = tokens[index]
        guard token.kind == .string else { return lexer.identifierValue(of: token) }
        let text = lexer.text(of: token)
        guard let quote = text.first else { return "" }
        let inner = text.dropFirst()
        return String(inner.last == quote ? inner.dropLast() : inner)
    }
}

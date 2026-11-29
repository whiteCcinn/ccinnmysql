import Foundation
import MySQLKit

/// Everything one request knows before its candidates are collected.
struct CompletionContext: Sendable {
    let schema: SchemaSnapshot
    let options: CompletionOptions
    /// `CompletionRequest.invocation`.
    let invocation: Int
    let lexer: SQLLexer
    /// The statement's significant tokens.
    let tokens: [SQLToken]
    let outline: SQLOutline
    let position: CompletionPosition
    /// The name being completed, its quotes included.
    let replacementRange: Range<Int>
    let isQuoted: Bool

    /// Where the name being completed starts.
    var cursor: Int { replacementRange.lowerBound }

    /// Asked for again: every loaded database, every function and keyword.
    var isWidened: Bool { invocation >= 2 }

    var block: SQLOutline.Block? {
        outline.blocks.indices.contains(position.block) ? outline.blocks[position.block] : nil
    }

    /// The index of the first token that does not end before `offset`.
    func tokenIndex(at offset: Int) -> Int {
        var low = 0
        var high = tokens.count
        while low < high {
            let middle = (low + high) / 2
            if tokens[middle].range.upperBound <= offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The token after the name being completed.
    var nextToken: SQLToken? {
        let index = tokenIndex(at: max(replacementRange.upperBound, cursor))
        return tokens.indices.contains(index) ? tokens[index] : nil
    }

    func isPunctuation(_ token: SQLToken, _ unit: UInt16) -> Bool {
        token.kind == .punctuation && lexer.units.indices.contains(token.range.lowerBound) && lexer.units[token.range.lowerBound] == unit
    }

    /// `(` follows the name on its line: what it names is a call already.
    var isFollowedByCall: Bool {
        guard let next = nextToken, isPunctuation(next, 0x28), next.range.lowerBound >= replacementRange.upperBound else { return false }
        return lexer.units[replacementRange.upperBound..<next.range.lowerBound].allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    /// A dot follows the name on its line: what it names qualifies something already.
    var isFollowedByDot: Bool {
        guard let next = nextToken, isPunctuation(next, 0x2E), next.range.lowerBound >= replacementRange.upperBound else { return false }
        return lexer.units[replacementRange.upperBound..<next.range.lowerBound].allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    /// The keyword in upper case; `nil` for any other token.
    func word(of token: SQLToken) -> String? { token.kind == .keyword ? lexer.text(of: token).uppercased() : nil }

    /// How a name goes into the text.
    func written(_ name: String) -> String { isQuoted ? SQLText.quoteIdentifier(name) : CompletionEngine.quoteIfNeeded(name) }

    /// `a.b` with each part quoted where it must be.
    func qualified(_ parts: [String]) -> String { parts.map(written).joined(separator: ".") }
}

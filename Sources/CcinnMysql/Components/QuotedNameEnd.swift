import CcinnMysqlKit
import Foundation

/// Where a quoted name ends is told by the quotes on its line, and one in a string or a comment, or another stray one, can
/// mislead: an item would then take the text up to that quote, or leave the name's own closing quote behind. The rest of
/// the line tells: read on from the right end, its names and strings close.
struct QuotedNameEnd {
    private let text: NSString
    private let name: Range<Int>
    private let cursor: Int
    private let quote: unichar
    private let lineEnd: Int

    /// A longer rest of a line is not read with every key.
    private static let longestRest = 20_000

    /// `nil` when `name` is no quoted name of `text` with the cursor in it.
    private init?(_ name: Range<Int>, cursor: Int, in text: NSString) {
        guard name.lowerBound >= 0, name.lowerBound < cursor, cursor <= name.upperBound, name.upperBound <= text.length else { return nil }
        var lineEnd = name.upperBound
        while lineEnd < text.length, text.character(at: lineEnd) != 0x0A, text.character(at: lineEnd) != 0x0D { lineEnd += 1 }
        self.text = text
        self.name = name
        self.cursor = cursor
        quote = text.character(at: name.lowerBound)
        self.lineEnd = lineEnd
    }

    /// Whether the rest of the line speaks against `name`, the range of the quoted name at `cursor`, ending where it does.
    static func isInDoubt(_ name: Range<Int>, cursor: Int, in text: NSString) -> Bool {
        guard let end = QuotedNameEnd(name, cursor: cursor, in: text), end.lineEnd - cursor <= longestRest else { return false }
        return end.isClosed ? end.mayBeOpen : end.mayBeClosed
    }

    /// The range ends with the name's closing quote.
    private var isClosed: Bool { name.upperBound > cursor && text.character(at: name.upperBound - 1) == quote }

    /// Read as closed: without its quote, as a name that ends after the letters at the cursor, the line reads as well.
    private var mayBeOpen: Bool {
        let end = endOfLetters
        // Letters up to the quote: there is no other way to read it.
        return end != name.upperBound - 1 && closes(from: end)
    }

    /// Read as open: the quote is right there, or the line only reads on from the next one.
    private var mayBeClosed: Bool {
        guard let next = nextQuote else { return false }
        return next == name.upperBound || (!closes(from: name.upperBound) && closes(from: next + 1))
    }

    private var endOfLetters: Int {
        var index = cursor
        while index < lineEnd, Self.isLetter(text.character(at: index)) { index += 1 }
        return index
    }

    private var nextQuote: Int? {
        (name.upperBound..<lineEnd).first { text.character(at: $0) == quote }
    }

    private static func isLetter(_ unit: unichar) -> Bool {
        switch unit {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x24: true
        default: unit >= 0x80
        }
    }

    /// Every name and string that opens in the rest of the line from `start` also closes in it.
    private func closes(from start: Int) -> Bool {
        let lexer = SQLLexer(text.substring(with: NSRange(location: start, length: max(0, lineEnd - start))))
        return lexer.tokens().allSatisfy { token in
            guard token.kind == .string || token.kind == .quotedIdentifier else { return true }
            return token.range.count >= 2 && lexer.units[token.range.upperBound - 1] == lexer.units[token.range.lowerBound]
        }
    }
}

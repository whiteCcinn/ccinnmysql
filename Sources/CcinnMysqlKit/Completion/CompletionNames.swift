import Foundation

/// Where names begin and end in a text, as the engine and a list narrowed while it is open must both see it.
struct CompletionNames {
    /// UTF-16 units: how many, and each.
    let count: Int
    let unit: (Int) -> UInt16

    init(_ units: [UInt16]) {
        count = units.count
        unit = { units[$0] }
    }

    init(_ text: NSString) {
        count = text.length
        unit = { text.character(at: $0) }
    }

    /// After the letters and digits at `cursor`.
    func endOfPlainName(from cursor: Int) -> Int {
        var index = max(0, cursor)
        while index < count, SQLLexer.isIdentifierPart(unit(index)) { index += 1 }
        return index
    }

    /// The name being typed at `start`, with the cursor at `cursor`: nothing typed yet, it is empty, and what follows is the
    /// next word, not the rest of this one.
    func endOfPlainName(openedAt start: Int, cursor: Int) -> Int { cursor <= start ? cursor : endOfPlainName(from: cursor) }

    /// Where a quoted name ends.
    struct QuotedName: Equatable {
        let end: Int
        /// It ends with its closing quote.
        let isClosed: Bool
    }

    /// What decides whether a quoted text with other characters than letters is a name.
    enum Question: Hashable, Sendable {
        /// It is one the position offers.
        case whole(String)
        /// One the position offers begins with it.
        case beginning(String)
    }

    /// The quoted name opened at `start`, with the cursor in it. Every quote may be the one that opens another name, so the
    /// next one closes this name only where nothing else fits:
    /// 1. only letters stand between the two, or
    /// 2. the cursor is in the last letters before it, what is typed can belong to a name, and the rest of the line, read as
    ///    the session reads it, leaves no name open, or
    /// 3. all between them is a name the position offers.
    /// `answer` says what the position offers; it is asked only when letters do not decide.
    /// Otherwise it ends with the letters at the cursor, and the rest of the line is left alone. `nil` when the name at the
    /// cursor is another one, not opened by this quote.
    func quotedName(openedAt start: Int, cursor: Int, mode: SQLLexingMode, answer: (Question) -> Bool) -> QuotedName? {
        guard start >= 0, start < count, start < cursor, cursor <= count else { return nil }
        let quote = unit(start)
        if let closing = closingQuote(openedAt: start) {
            let content = (start + 1)..<closing
            let typed = content.clamped(to: content.lowerBound..<max(content.lowerBound, min(cursor, closing)))
            let after = typed.upperBound..<closing
            let closes: Bool
            if isLetters(content, or: quote) {
                closes = true
            } else if content.count > Self.maxNameLength {
                closes = false
            } else if isRest(after, of: typed, quote), leavesNoNameOpen(after: closing + 1, mode),
                      !hasPunctuation(typed) || answer(.beginning(value(of: typed, quote: quote))) {
                closes = true
            } else {
                closes = answer(.whole(value(of: content, quote: quote)))
            }
            if closes { return cursor <= closing + 1 ? QuotedName(end: closing + 1, isClosed: true) : nil }
        }
        guard isLetters((start + 1)..<cursor, or: nil) else { return nil }
        return QuotedName(end: endOfPlainName(openedAt: start + 1, cursor: cursor), isClosed: false)
    }

    /// The length of the longest name, in UTF-16 units: 64 characters, each in quotes twice as long at most.
    private static let maxNameLength = 256
    /// A longer rest of a line is not read with every key.
    private static let longestRest = 20_000

    /// The next quote on the line that is not one of a pair (`` `` `` stands for a quote in the name).
    private func closingQuote(openedAt start: Int) -> Int? {
        let quote = unit(start)
        var index = start + 1
        while index < count, !endsLine(index) {
            guard unit(index) == quote else {
                index += 1
                continue
            }
            guard isDoubled(at: index) else { return index }
            index += 2
        }
        return nil
    }

    /// Letters and digits, and `quote`, which inside a name is always doubled.
    private func isLetters(_ range: Range<Int>, or quote: UInt16?) -> Bool {
        range.allSatisfy { SQLLexer.isIdentifierPart(unit($0)) || unit($0) == quote }
    }

    /// Letters, and the closing brackets of those opened in `typed`: the editor writes them in pairs.
    private func isRest(_ range: Range<Int>, of typed: Range<Int>, _ quote: UInt16) -> Bool {
        var open = typed.reduce(0) { $0 + (unit($1) == 0x28 ? 1 : unit($1) == 0x29 ? -1 : 0) }
        return range.allSatisfy { index in
            guard unit(index) == 0x29 else { return isLetters(index..<(index + 1), or: quote) }
            open -= 1
            return open >= 0
        }
    }

    /// Characters that are punctuation of a statement far more often than part of a name: `, ( ) ; = . ' " < > *`.
    private static let punctuation: Set<UInt16> = [0x2C, 0x28, 0x29, 0x3B, 0x3D, 0x2E, 0x27, 0x22, 0x3C, 0x3E, 0x2A]

    private func hasPunctuation(_ range: Range<Int>) -> Bool { range.contains { Self.punctuation.contains(unit($0)) } }

    /// The rest of the line from `start`, as the session lexes it, strings and comments included.
    private func leavesNoNameOpen(after start: Int, _ mode: SQLLexingMode) -> Bool {
        var end = min(start, count)
        while end < count, !endsLine(end), end - start < Self.longestRest { end += 1 }
        let lexer = SQLLexer(String(decoding: (min(start, end)..<end).map(unit), as: UTF16.self), mode: mode)
        guard let last = lexer.tokens().last, last.kind == .quotedIdentifier else { return true }
        return !lexer.isUnterminated(last)
    }

    private func value(of range: Range<Int>, quote: UInt16) -> String {
        let quoted = String(decoding: range.map(unit), as: UTF16.self)
        let mark = String(decoding: [quote], as: UTF16.self)
        return quoted.replacingOccurrences(of: mark + mark, with: mark)
    }

    /// A letter or digit right at `end` would become part of a name written there.
    func continuesName(at end: Int) -> Bool { end >= 0 && end < count && SQLLexer.isIdentifierPart(unit(end)) }

    private func endsLine(_ index: Int) -> Bool { unit(index) == 0x0A || unit(index) == 0x0D }

    private func isDoubled(at index: Int) -> Bool { index + 1 < count && unit(index) == unit(index + 1) }
}

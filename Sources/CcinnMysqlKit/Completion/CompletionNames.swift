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

    /// After the closing quote of the name opened at `start`; after the letters at the cursor when it has none.
    func endOfQuotedName(openedAt start: Int, cursor: Int) -> Int {
        guard isClosed(openedAt: start) else { return endOfPlainName(openedAt: start + 1, cursor: cursor) }
        let quote = unit(start)
        var index = max(cursor, start + 1)
        while index < count, !endsLine(index) {
            guard unit(index) == quote else {
                index += 1
                continue
            }
            guard isDoubled(at: index) else { return index + 1 }
            index += 2
        }
        return endOfPlainName(from: cursor)
    }

    /// Whether the quote at `start` has a closing one: right after a plain name, or, when its name has other characters,
    /// because the quotes from here to the end of its line come in pairs. An odd one out is open, and the next quote opens
    /// another name.
    func isClosed(openedAt start: Int) -> Bool {
        guard start >= 0, start < count else { return false }
        let quote = unit(start)
        let end = endOfPlainName(from: start + 1)
        if end < count, unit(end) == quote, end == start + 1 || !isDoubled(at: end) { return true }
        var quotes = 0
        var index = start
        while index < count, !endsLine(index) {
            if unit(index) == quote { quotes += 1 }
            index += 1
        }
        return quotes.isMultiple(of: 2)
    }

    /// A letter or digit right at `end` would become part of a name written there.
    func continuesName(at end: Int) -> Bool { end >= 0 && end < count && SQLLexer.isIdentifierPart(unit(end)) }

    private func endsLine(_ index: Int) -> Bool { unit(index) == 0x0A || unit(index) == 0x0D }

    private func isDoubled(at index: Int) -> Bool { index + 1 < count && unit(index) == unit(index + 1) }
}

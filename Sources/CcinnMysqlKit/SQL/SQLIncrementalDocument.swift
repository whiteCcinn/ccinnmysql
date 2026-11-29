import Foundation

/// A script with its tokens and the ranges of its statements, kept up to date edit by edit: an edit costs what it changes,
/// not the length of the script. At any time they are exactly what `SQLLexer.tokens()` and `SQLStatementSplitter.split`
/// find in the text.
///
/// After an edit, reading starts at a place before it that nothing at or after the edit could have influenced, and stops
/// where the new reading meets the old one behind the edit: from there on both would go on alike, so what follows only
/// moves. An edit that changes how the rest reads (an opening quote) is read to the end; its tokens in portions, since
/// only those on screen are needed at once (`tokenIndices(in:)`, `readOn(_:)`).
public struct SQLIncrementalDocument: Sendable {
    public let mode: SQLLexingMode
    /// The text.
    public private(set) var units: [UInt16]
    /// The ranges of `SQLStatementSplitter.split(text, mode:)`.
    public private(set) var statements: [Range<Int>]
    /// The part of the text whose tokens the last edit may have changed. Elsewhere they are what they were, moved.
    public private(set) var lastRead: Range<Int>
    /// How far the tokens are known.
    public private(set) var readLength: Int
    /// The tokens up to `readLength`, `exactCount` of them, and then a run of tokens an earlier text had further behind:
    /// once reading meets one of them, the rest is known.
    private var storage: [SQLToken]
    private var exactCount: Int
    private var marks: [StatementMark]
    /// The delimiters marks refer to: `;`, and those set by DELIMITER lines. Never empty.
    private var delimiters: [[UInt16]]

    /// Where reading statements can start or stop: after a delimiter, and now and then inside a long statement.
    private struct StatementMark: Sendable {
        var position: Int
        /// Where the statement being read there starts; `position` itself after a delimiter.
        var start: Int
        var delimiter: Int

        var isBetweenStatements: Bool { start == position }
    }

    /// How much of the text an edit reads at once.
    public static let readingPortion = 24_000
    /// Statements longer than this get marks inside.
    private static let markSpacing = 1_024
    /// What a token is never depends on units further behind its end (`--` needs a blank, `1e+` a digit), except for what
    /// `isOpenBitOrHexString` finds.
    private static let tokenLookahead = 3
    /// The same for the place a statement ends, and for a DELIMITER word before it.
    private static let statementLookahead = 16

    public init(_ text: String, mode: SQLLexingMode = .standard) {
        self.init(units: Array(text.utf16), mode: mode)
    }

    /// Reads the statements of the whole text, and the tokens of its first `portion` units.
    public init(units: [UInt16], mode: SQLLexingMode = .standard, reading portion: Int = .max) {
        self.mode = mode
        self.units = units
        storage = []
        exactCount = 0
        readLength = 0
        lastRead = 0..<0
        statements = []
        marks = [StatementMark(position: 0, start: 0, delimiter: 0)]
        delimiters = [[0x3B]]
        readTokens(from: 0, upTo: max(0, portion))
        readStatements(around: 0..<0, replacedBy: units.count)
    }

    public var length: Int { units.count }

    // MARK: Editing

    /// Puts `replacement` in the place of `range`; `false`, and nothing is changed, when the text has no such range.
    /// Tokens behind the edit are read again as far as they change, but no more than `portion` units of them.
    @discardableResult
    public mutating func replace(_ range: Range<Int>, with replacement: [UInt16], reading portion: Int = readingPortion) -> Bool {
        guard range.lowerBound >= 0, range.upperBound <= units.count else { return false }
        units.replaceSubrange(range, with: replacement)
        followTokens(range, replacedBy: replacement.count, portion: portion)
        readStatements(around: range, replacedBy: replacement.count)
        return true
    }

    // MARK: Tokens

    /// As `SQLLexer(text, mode:).tokens()`.
    public var tokens: [SQLToken] {
        guard !isRead else { return storage }
        var copy = self
        copy.readOn(.max)
        return copy.storage
    }

    /// The tokens of the whole text are known.
    public var isRead: Bool { readLength == units.count }

    /// The token at `index`, one of `tokenIndices(in:)`.
    public func token(at index: Int) -> SQLToken? { index >= 0 && index < exactCount ? storage[index] : nil }

    /// The tokens that overlap `range`, which are read if they are not known yet.
    public mutating func tokenIndices(in range: Range<Int>) -> Range<Int> {
        if range.upperBound > readLength { readOn(range.upperBound - readLength) }
        let first = Self.partition(storage, 0..<exactCount) { $0.range.upperBound > range.lowerBound }
        let end = Self.partition(storage, first..<exactCount) { $0.range.lowerBound >= range.upperBound }
        return first..<end
    }

    /// Reads `portion` more units, if that many are not read yet.
    public mutating func readOn(_ portion: Int) {
        guard !isRead else { return }
        readTokens(from: exactCount, upTo: limit(from: readLength, portion: max(1, portion), guide: exactCount))
    }

    /// Follows an edit: `edited` of the old text is `count` units of the new one.
    private mutating func followTokens(_ edited: Range<Int>, replacedBy count: Int, portion: Int) {
        let delta = count - edited.count
        let wasRead = exactCount == storage.count && readLength == units.count - delta
        // Tokens an earlier text had are no guide any more up to the end of the edit.
        let stale = Self.partition(storage, exactCount..<storage.count) { $0.range.lowerBound >= edited.upperBound }
        if stale > exactCount { storage.removeSubrange(exactCount..<stale) }

        let isKnown = wasRead || edited.lowerBound < readLength + Self.tokenLookahead || (exactCount > 0 && isOpenBitOrHexString(exactCount - 1))
        guard isKnown else {
            // Not read that far yet.
            move(exactCount..<storage.count, by: delta)
            lastRead = edited.lowerBound..<(edited.lowerBound + count)
            return
        }
        let first = firstToken(changedBy: edited.lowerBound)
        // Known tokens behind the edit: reading can meet them.
        let behind = Self.partition(storage, first..<exactCount) { $0.range.lowerBound >= edited.upperBound }
        storage.removeSubrange(first..<behind)
        move(first..<storage.count, by: delta)
        let known = (count: exactCount - (behind - first), length: wasRead ? units.count : readLength + delta)
        exactCount = first
        readLength = first > 0 ? storage[first - 1].range.upperBound : 0
        let editedEnd = edited.lowerBound + count
        readTokens(from: first, upTo: limit(from: editedEnd, portion: portion, guide: known.count), known: known)
    }

    /// Where reading from `position` stops: after `portion` units, or somewhat later if it can meet an earlier text's
    /// tokens there, the first one being at the index `guide`.
    private func limit(from position: Int, portion: Int, guide: Int) -> Int {
        let (limit, overflows) = position.addingReportingOverflow(max(0, portion))
        guard !overflows else { return .max }
        guard guide < storage.count else { return limit }
        let meeting = storage[min(guide + 8, storage.count - 1)].range.upperBound
        return meeting > limit && meeting - limit <= portion ? meeting + 1 : limit
    }

    /// Reads from `readLength`, where the first `first` tokens end, until the reading meets an old token behind the edit,
    /// reaches `limit`, or the end. Those old tokens follow at `first`, moved already. The ones up to the index
    /// `known.count` continue to `known.length`; the others are an earlier text's.
    private mutating func readTokens(from first: Int, upTo limit: Int, known: (count: Int, length: Int)? = nil) {
        let start = readLength
        let lexer = SQLLexer(units: units, mode: mode)
        var next = first
        var isMet = false
        var isCut = false
        let context = max(0, first - SQLLexer.contextLength)
        var read = Array(storage[context..<first])
        let kept = read.count
        lexer.scan(from: start, into: &read) { (token: SQLToken) -> Bool in
            while next < storage.count, storage[next].range.lowerBound < token.range.lowerBound { next += 1 }
            if next < storage.count, storage[next] == token, !lexer.isDot(token) {
                // Behind a token other than a dot, reading depends on the units to come alone.
                isMet = true
                return false
            }
            isCut = token.range.upperBound >= limit
            return !isCut
        }
        read.removeFirst(kept)
        let end = read.last?.range.upperBound ?? start
        if isMet {
            read.removeLast()
            let knows = known.map { next < $0.count } ?? false
            lastRead = start..<max(start, storage[next].range.lowerBound)
            storage.replaceSubrange(first..<next, with: read)
            // Met where the old tokens were known: they are up to where they were. Otherwise up to the end.
            exactCount = knows ? (known?.count ?? next) - (next - first) + read.count : storage.count
            readLength = knows ? known?.length ?? units.count : units.count
            return
        }
        // What was known, but not up to the end, is no guide to the end.
        if let known, isCut, known.length < units.count { next = max(next, known.count) }
        if isCut { next = Self.partition(storage, next..<storage.count) { $0.range.lowerBound >= end } } else { next = storage.count }
        storage.replaceSubrange(first..<next, with: read)
        exactCount = first + read.count
        readLength = isCut ? end : units.count
        lastRead = start..<units.count
    }

    /// The first known token that a change of the units from `offset` on can change.
    private func firstToken(changedBy offset: Int) -> Int {
        var first = Self.partition(storage, 0..<exactCount) { $0.range.upperBound + Self.tokenLookahead > offset }
        // `x'41zz'` is `x` and a string because of the `zz`, however far behind.
        while first > 0, isOpenBitOrHexString(first - 1) { first -= 1 }
        return first
    }

    /// The name `x` or `b` right before a quote: with other digits there, both are one literal.
    private func isOpenBitOrHexString(_ index: Int) -> Bool {
        let range = storage[index].range
        guard storage[index].kind == .identifier, range.count == 1, range.upperBound < units.count else { return false }
        let letter = units[range.lowerBound] | 0x20
        return (letter == 0x78 || letter == 0x62) && units[range.upperBound] == 0x27
    }

    private mutating func move(_ range: Range<Int>, by delta: Int) {
        guard delta != 0, !range.isEmpty else { return }
        storage.withUnsafeMutableBufferPointer { (buffer: inout UnsafeMutableBufferPointer<SQLToken>) -> Void in
            for index in range { buffer[index] = buffer[index].moved(by: delta) }
        }
    }

    // MARK: Statements

    /// Brings the statements up to date, as `readTokens` does.
    private mutating func readStatements(around edited: Range<Int>, replacedBy count: Int) {
        let delta = count - edited.count
        // The last mark nothing from the edit on has influenced.
        let first = max(0, Self.partition(marks, from: 0) { $0.position + Self.statementLookahead > edited.lowerBound } - 1)
        let origin = marks[first]
        // The first old mark behind the edit, where the new reading can meet the old one.
        var next = Self.partition(marks, from: first + 1) { $0.position >= edited.upperBound }

        let state = SQLStatementScanner.State(index: origin.position, start: origin.start, hasText: !origin.isBetweenStatements,
                                              delimiter: delimiters[origin.delimiter])
        var scanner = SQLStatementScanner(units: units, mode: mode, state: state)
        var freshMarks: [StatementMark] = []
        var freshStatements: [Range<Int>] = []
        var lastMark = origin.position
        var met: StatementMark?

        reading: while true {
            while next < marks.count, marks[next].position + delta <= scanner.state.index { next += 1 }
            let oldMark = next < marks.count ? marks[next].position + delta : Int.max
            switch scanner.next(stoppingAt: min(oldMark, lastMark + Self.markSpacing)) {
            case let .end(statement):
                if let statement { freshStatements.append(statement) }
                break reading
            case let .statementEnd(statement):
                if let statement { freshStatements.append(statement) }
            case .delimiterCommand:
                break
            case .paused:
                // Before any statement text there is no mark: what follows may depend on the line it is on.
                guard scanner.hasText(before: scanner.state.index) else {
                    lastMark = scanner.state.index
                    continue reading
                }
            }
            let mark = StatementMark(position: scanner.state.index, start: scanner.state.start, delimiter: identifier(of: scanner.state.delimiter))
            while next < marks.count, marks[next].position + delta < mark.position { next += 1 }
            if next < marks.count, marks[next].position + delta == mark.position,
               marks[next].delimiter == mark.delimiter, marks[next].isBetweenStatements == mark.isBetweenStatements {
                met = mark
                break reading
            }
            freshMarks.append(mark)
            lastMark = mark.position
        }
        replaceStatements(from: origin.start, with: freshStatements, meeting: met, at: next, delta: delta)
        replaceMarks((first + 1)..<(met == nil ? marks.count : next), with: freshMarks, meeting: met, delta: delta)
    }

    /// Puts `fresh` in the place of the old statements from `start` up to the mark `next` where the new reading met the old
    /// one (`nil`: it did not), and moves the rest. Uses the old marks.
    private mutating func replaceStatements(from start: Int, with fresh: [Range<Int>], meeting met: StatementMark?, at next: Int, delta: Int) {
        let first = Self.partition(statements, from: 0) { $0.lowerBound >= start }
        var last = statements.count
        if met != nil {
            // Inside a statement, that statement goes on: it is the first one from its start on.
            let boundary = marks[next].start
            last = Self.partition(statements, from: first) { $0.lowerBound >= boundary }
        }
        // A statement the readings met in keeps its end, unless only blanks follow the place they met at.
        var goesOn: Range<Int>?
        if let met, !met.isBetweenStatements, last < statements.count,
           let text = SQLStatementSplitter.significantRange(units, met.start..<met.position) {
            let end = statements[last].upperBound
            goesOn = text.lowerBound..<(end > marks[next].position ? end + delta : text.upperBound)
        }
        statements.replaceSubrange(first..<last, with: fresh)
        let rest = first + fresh.count
        if delta != 0 {
            for index in rest..<statements.count {
                let range = statements[index]
                statements[index] = (range.lowerBound + delta)..<(range.upperBound + delta)
            }
        }
        if let goesOn { statements[rest] = goesOn }
    }

    private mutating func replaceMarks(_ range: Range<Int>, with fresh: [StatementMark], meeting met: StatementMark?, delta: Int) {
        marks.replaceSubrange(range, with: fresh)
        let rest = range.lowerBound + fresh.count
        if delta != 0 {
            for index in rest..<marks.count {
                marks[index].position += delta
                marks[index].start += delta
            }
        }
        guard let met, !met.isBetweenStatements else { return }
        var index = rest
        while index < marks.count, !marks[index].isBetweenStatements, index == rest || marks[index].start == marks[rest].start {
            index += 1
        }
        for inside in rest..<index { marks[inside].start = met.start }
    }

    private mutating func identifier(of delimiter: [UInt16]) -> Int {
        if let known = delimiters.firstIndex(of: delimiter) { return known }
        delimiters.append(delimiter)
        return delimiters.count - 1
    }

    /// The index of the first element from `start` on that meets `predicate`, which every one after it meets too.
    private static func partition<Element>(_ elements: [Element], from start: Int, where predicate: (Element) -> Bool) -> Int {
        partition(elements, min(start, elements.count)..<elements.count, where: predicate)
    }

    /// The same within `range` of the elements; its end when none does.
    private static func partition<Element>(_ elements: [Element], _ range: Range<Int>, where predicate: (Element) -> Bool) -> Int {
        var low = range.lowerBound
        var high = range.upperBound
        while low < high {
            let middle = (low + high) / 2
            if predicate(elements[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

private extension SQLToken {
    func moved(by delta: Int) -> SQLToken {
        SQLToken(kind: kind, range: Range(uncheckedBounds: (range.lowerBound + delta, range.upperBound + delta)))
    }
}

private extension SQLLexer {
    func isDot(_ token: SQLToken) -> Bool { token.kind == .punctuation && units[token.range.lowerBound] == 0x2E }
}

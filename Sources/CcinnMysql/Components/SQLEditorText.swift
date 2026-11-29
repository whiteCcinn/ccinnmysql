import AppKit
import CcinnMysqlKit

/// The text of an editor as the lexer reads it, and its lines. Follows every edit of the text storage, also those no
/// delegate hears of (an input method composing), so it always is what the storage holds.
@MainActor
final class SQLEditorText {
    /// Longer texts are neither coloured nor split.
    private let lengthLimit: Int
    /// `nil` for a text beyond `lengthLimit`.
    private(set) var document: SQLIncrementalDocument?
    private(set) var lines = SQLLineIndex(units: [])
    var mode: SQLLexingMode {
        didSet {
            guard mode != oldValue, let units = document?.units else { return }
            document = SQLIncrementalDocument(units: units, mode: mode, reading: SQLIncrementalDocument.readingPortion)
        }
    }

    init(mode: SQLLexingMode, lengthLimit: Int = 4_000_000) {
        self.mode = mode
        self.lengthLimit = lengthLimit
    }

    /// Reads the whole text.
    func read(_ storage: NSTextStorage) {
        let text = storage.mutableString
        let units = Self.units(of: text, NSRange(location: 0, length: text.length))
        lines = SQLLineIndex(units: units)
        document = units.count <= lengthLimit
            ? SQLIncrementalDocument(units: units, mode: mode, reading: SQLIncrementalDocument.readingPortion) : nil
    }

    /// Follows `edit`, which the storage has made already; `nil` could not be described. `false` when the whole text had to
    /// be read again.
    @discardableResult
    func follow(_ edit: SQLTextEdit?, in storage: NSTextStorage) -> Bool {
        guard let edit, lines.apply(edit), let length = document?.length, followsLimit(edit, length) else {
            read(storage)
            return false
        }
        let text = storage.mutableString
        let inserted = Self.units(of: text, NSRange(location: edit.range.lowerBound, length: edit.replacementLength))
        guard document?.replace(edit.range, with: inserted) == true, document?.length == text.length, lines.length == text.length else {
            read(storage)
            return false
        }
        return true
    }

    private func followsLimit(_ edit: SQLTextEdit, _ length: Int) -> Bool {
        length - edit.range.count + edit.replacementLength <= lengthLimit
    }

    private static func units(of text: NSString, _ range: NSRange) -> [UInt16] {
        guard range.location >= 0, range.length > 0, range.location <= text.length, range.length <= text.length - range.location else { return [] }
        return [UInt16](unsafeUninitializedCapacity: range.length) { (buffer: inout UnsafeMutableBufferPointer<UInt16>, count: inout Int) -> Void in
            if let start = buffer.baseAddress { text.getCharacters(start, range: range) }
            count = range.length
        }
    }

    // MARK: Tokens

    /// Calls `body` with every token that overlaps `range`, and whether it is the name of a function being called.
    func forEachToken(in range: Range<Int>, _ body: (SQLToken, Bool) -> Void) {
        guard let indices = document?.tokenIndices(in: range), let document else { return }
        for index in indices {
            guard let token = document.token(at: index) else { return }
            body(token, isFunctionName(token, at: index, in: document))
        }
    }

    /// The part of the text that the last edit may have changed the colours of. Whether a name is a function's depends on
    /// the token after it, so the one before what was read again belongs to it.
    var changedRange: Range<Int>? {
        guard let read = document?.lastRead, let known = document?.readLength else { return nil }
        guard read.lowerBound > 0, read.lowerBound <= known, let before = document?.tokenIndices(in: (read.lowerBound - 1)..<read.lowerBound).first,
              let token = document?.token(at: before) else { return read }
        return min(token.range.lowerBound, read.lowerBound)..<read.upperBound
    }

    private func isFunctionName(_ token: SQLToken, at index: Int, in document: SQLIncrementalDocument) -> Bool {
        guard token.kind == .identifier, let next = document.token(at: index + 1), next.kind == .punctuation,
              document.units[next.range.lowerBound] == 0x28 else { return false }
        return SQLFunctions.names.contains(String(decoding: document.units[token.range], as: UTF16.self).uppercased())
    }

    // MARK: Statements

    private var statements: [Range<Int>] { document?.statements ?? [] }

    /// The statement the cursor is in or after, where there are several.
    func statement(at cursor: Int) -> Range<Int>? {
        let statements = statements
        guard statements.count > 1 else { return nil }
        let next = statements.firstIndex(startingAfter: cursor)
        return next > 0 ? statements[next - 1] : nil
    }

    /// From the start of the statement at `cursor` to the start of the next one.
    func statementRange(at cursor: Int, length: Int) -> Range<Int>? {
        let statements = statements
        let next = statements.firstIndex(startingAfter: cursor)
        let start = min(next > 0 ? statements[next - 1].lowerBound : 0, cursor)
        let end = max(next < statements.count ? statements[next].lowerBound : length, cursor)
        return start <= end ? start..<end : nil
    }
}

private extension [Range<Int>] {
    /// The index of the first range that starts after `position`; the count when there is none. The ranges are in order.
    func firstIndex(startingAfter position: Int) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if self[middle].lowerBound > position { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

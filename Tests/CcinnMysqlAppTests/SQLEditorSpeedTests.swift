import AppKit
@testable import CcinnMysqlKit
import Observation
import SwiftUI
import Testing
@testable import CcinnMysql

/// The editor follows every edit of its text storage: what it knows of the text, and how the text is coloured, is what it
/// would be had it read the whole text again.
@Suite("SQL editor follows its text", .serialized)
@MainActor
struct SQLEditorSpeedTests {
    static let script = "SELECT a.id, count(*) FROM orders a WHERE a.x = 'y';\n-- note\nUPDATE `t` SET b = 1.5 /* c */;\nSELECT @v, \"q\"\n"

    // MARK: The text

    @Test func typingAndDeleting() async {
        let editor = FollowedEditor(Self.script)
        for (position, typed) in [(0, "x"), (10, "'"), (10, "\""), (20, "/*"), (25, ";"), (60, "--"), (61, "\n"), (80, "`")] {
            editor.type(typed, at: position)
            await editor.check("typed \(typed) at \(position)")
        }
        for position in [3, 12, 12, 13, 40] {
            editor.textView.setSelectedRange(NSRange(location: position, length: 0))
            editor.textView.deleteBackward(nil)
            await editor.check("deleted before \(position)")
        }
        editor.textView.setSelectedRange(NSRange(location: 5, length: 60))
        editor.textView.deleteBackward(nil)
        await editor.check("deleted a selection")
        editor.textView.selectAll(nil)
        editor.textView.insertText("", replacementRange: editor.textView.selectedRange())
        await editor.check("deleted everything")
        editor.type("SELECT 1; SELECT '名 \u{1F600}'", at: 0)
        await editor.check("typed into nothing")
    }

    /// Whether a name is a function's depends on what follows it, however far behind.
    @Test func aParenthesisFarBehindAName() async {
        let editor = FollowedEditor("SELECT count      , a")
        editor.type("(", at: 18)
        await editor.check("made a call")
        editor.textView.setSelectedRange(NSRange(location: 19, length: 0))
        editor.textView.deleteBackward(nil)
        await editor.check("made a name")
    }

    /// Underlines move with their text; one whose statement is edited goes, however far from the edit it is.
    @Test func underlinesFollowTheirDiagnostics() async {
        let text = "SELECT a, b, c, d, e FROM t WHERE x = 1 AND y FORM z;\nSELECT 2 FORM u"
        let first = SQLDiagnostic(range: 46..<50, scope: 0..<52, severity: .error, source: .server, message: "first")
        let second = SQLDiagnostic(range: 63..<67, scope: 54..<69, severity: .warning, source: .server, message: "second")
        let editor = FollowedEditor(text, diagnostics: [first, second])
        editor.harness.coordinator.diagnosticsDidChange()
        await editor.check("marked")
        editor.type("x", at: 53)
        #expect(editor.harness.coordinator.diagnostics.count == 2)
        await editor.check("moved")
        editor.type("z", at: 8)
        #expect(editor.harness.coordinator.diagnostics.count == 1, "the first statement changed")
        await editor.check("one gone")
        editor.harness.diagnostics = []
        editor.harness.render()
        await editor.check("none left")
    }

    @Test func undoAndRedo() async {
        let editor = FollowedEditor(Self.script)
        for (position, typed) in [(10, "'"), (30, "; SELECT 2;"), (0, "/* x */"), (50, "\n\n")] {
            editor.textView.breakUndoCoalescing()
            editor.type(typed, at: position)
        }
        for step in 0..<4 {
            editor.textView.undoManager?.undo()
            await editor.check("undo \(step)")
        }
        #expect(editor.text == Self.script)
        for step in 0..<4 {
            editor.textView.undoManager?.redo()
            await editor.check("redo \(step)")
        }
    }

    @Test func pastesAndReplacements() async {
        let editor = FollowedEditor(Self.script)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("INSERT INTO t VALUES (1, 'a;b');\r\nSELECT \u{1F600};", forType: .string)
        for position in [0, 30, editor.length] {
            editor.textView.setSelectedRange(NSRange(location: position, length: min(3, editor.length - position)))
            _ = editor.textView.readSelection(from: pasteboard)
            await editor.check("pasted at \(position)")
        }
        editor.textView.setSelectedRange(NSRange(location: 0, length: 70))
        editor.textView.toggleComment()
        await editor.check("commented")
        let outcome = editor.textView.replace(NSRange(location: 4, length: 20), of: editor.text, with: "x 'y' z", actionName: "Format SQL",
                                              selecting: NSRange(location: 0, length: 0))
        #expect(outcome == .replaced)
        await editor.check("replaced")
    }

    /// Several edits in one editing session reach the delegate as their union.
    @Test func editsInSeveralPlacesAtOnce() async {
        let editor = FollowedEditor(Self.script)
        guard let storage = editor.textView.textStorage else { return }
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 70, length: 4), with: "'")
        storage.replaceCharacters(in: NSRange(location: 5, length: 0), with: "/* one */ ")
        storage.replaceCharacters(in: NSRange(location: 40, length: 2), with: "")
        storage.endEditing()
        editor.checkText("three edits")
        editor.textView.didChangeText()
        await editor.check("three edits")
        storage.beginEditing()
        storage.setAttributedString(NSAttributedString(string: "DELIMITER //\nSELECT 1; x//\n"))
        storage.mutableString.append("DELIMITER ;\nSELECT 2;")
        storage.endEditing()
        editor.checkText("another text")
        editor.textView.didChangeText()
        await editor.check("another text")
        storage.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 3))
        await editor.check("attributes only")
    }

    /// Marked text changes the storage, and the delegate hears of no change.
    @Test func composing() async {
        let editor = FollowedEditor(Self.script)
        editor.textView.setSelectedRange(NSRange(location: 7, length: 0))
        for (marked, replaced) in [("ㄋ", NSNotFound), ("ㄋㄧ", NSNotFound), ("'你", NSNotFound), ("你好;", NSNotFound)] {
            editor.textView.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0),
                                          replacementRange: NSRange(location: replaced, length: 0))
            editor.checkText("composing \(marked)")
        }
        editor.textView.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        await editor.check("committed")
        editor.textView.setMarkedText("\"ㄏ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.checkText("composing again")
        editor.textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.textView.unmarkText()
        editor.checkText("called off")
        editor.type("x", at: 3)
        await editor.check("typed after it")
    }

    @Test func textsFromTheBinding() async {
        let editor = FollowedEditor(Self.script)
        // Also one exactly as long as the text it replaces.
        for text in ["SELECT 1; SELECT 2", "SELECT '; SELECT 2", "", "'", String(repeating: "SELECT 'a;b';\n", count: 6_000), "e\u{301}", "\u{E9}"] {
            editor.harness.text = text
            editor.harness.render()
            #expect(editor.text.utf16.elementsEqual(text.utf16))
            await editor.check("given \(text.prefix(20).debugDescription)")
        }
        editor.type("a", at: 0)
        editor.harness.render()
        #expect(editor.text == "a\u{E9}", "what was typed stays")
        #expect(editor.harness.text == "a\u{E9}")
    }

    /// The binding's string is compared once; another one with the same letters is not put in the editor's place.
    @Test func anEqualTextIsNotReplaced() async {
        let editor = FollowedEditor(Self.script)
        editor.type("x", at: 0)
        editor.textView.setSelectedRange(NSRange(location: 4, length: 2))
        editor.harness.selection = editor.textView.selectedRange()
        editor.harness.text = String(decoding: Array(editor.text.utf8), as: UTF8.self)
        editor.harness.render()
        #expect(editor.textView.selectedRange() == NSRange(location: 4, length: 2))
        #expect(editor.textView.undoManager?.canUndo == true)
        await editor.check("rendered")
    }

    @Test func theModeOfTheSession() async {
        let editor = FollowedEditor("SELECT 'C:\\'; SELECT \"a;b\"; x")
        for mode in SQLIncrementalModes.all {
            editor.harness.coordinator.update(from: editor.editor(mode: mode))
            editor.mode = mode
            await editor.check("mode \(mode)")
            editor.type("'", at: 9)
            await editor.check("typed under \(mode)")
        }
    }

    /// Whatever is done in whatever order.
    @Test(arguments: 0..<5)
    func randomEditing(seed: Int) async {
        var generator = SplitMix(seed: UInt64(seed) &* 101 &+ 7)
        let pieces = ["'", "\"", "`", "/*", "*/", "-- ", "\n", ";", " ", "a", "SELECT", "1.5", "x'41'", "@v", "(", "count(", "名", "\u{1F600}", "\r\n", "\nDELIMITER //\n", "//"]
        let marks: [Range<Int>] = [3..<9, 20..<31, 60..<64, 90..<100]
        let diagnostics = marks.enumerated().map { (index: Int, range: Range<Int>) -> SQLDiagnostic in
            SQLDiagnostic(range: range, scope: max(0, range.lowerBound - 15)..<(range.upperBound + 10), severity: index == 0 ? .warning : .error,
                          source: index < 2 ? .local : .server, message: "m")
        }
        let editor = FollowedEditor(String(repeating: Self.script, count: 1 + seed * 10), diagnostics: diagnostics)
        editor.harness.coordinator.diagnosticsDidChange()
        for step in 0..<70 {
            let location = Int.random(in: 0...editor.length, using: &generator)
            let removed = min(editor.length - location, Int.random(in: 0...6, using: &generator))
            let piece = pieces.randomElement(using: &generator) ?? "a"
            let range = NSRange(location: location, length: removed)
            switch Int.random(in: 0..<8, using: &generator) {
            case 0: editor.textView.undoManager?.undo()
            case 1: editor.textView.undoManager?.redo()
            case 2:
                editor.textView.setSelectedRange(range)
                editor.textView.deleteBackward(nil)
            case 3:
                editor.textView.setSelectedRange(range)
                editor.textView.setMarkedText(piece, selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                editor.checkText("seed \(seed), step \(step), composing")
                editor.textView.insertText(piece, replacementRange: NSRange(location: NSNotFound, length: 0))
            case 4:
                editor.harness.placeCaret(location)
                editor.textView.scrollRangeToVisible(NSRange(location: location, length: 0))
            case 5:
                editor.harness.diagnostics = editor.harness.coordinator.diagnostics
                editor.harness.render()
            default:
                editor.textView.setSelectedRange(range)
                editor.textView.insertText(piece, replacementRange: range)
            }
            await editor.check("seed \(seed), step \(step)")
        }
    }

    // MARK: Statements

    @Test func theStatementAtTheCursor() {
        let editor = FollowedEditor("SELECT 1; SELECT 2;\n\n  SELECT 3")
        editor.harness.coordinator.textChanged()
        let expected: [(Int, Range<Int>)] = [(0, 0..<10), (8, 0..<10), (9, 0..<10), (10, 10..<23), (19, 10..<23), (22, 10..<23), (23, 23..<31), (31, 23..<31)]
        for (cursor, range) in expected {
            #expect(editor.harness.coordinator.completionStatementRange(at: cursor) == range, "\(cursor)")
        }
    }

    // MARK: A script that cannot be watched whole

    /// A key in a long script is followed by reading its surroundings, and colouring them.
    @Test func aKeyReadsLittleOfALongScript() async {
        let editor = FollowedEditor(String(repeating: Self.script, count: 600), scrolls: true)
        editor.type("x", at: 4)
        for position in [5, editor.length / 2, editor.length] {
            editor.textView.setSelectedRange(NSRange(location: position, length: 0))
            editor.textView.scrollRangeToVisible(NSRange(location: position, length: 0))
            editor.type("y", at: position)
            let read = editor.harness.coordinator.editorText.document?.lastRead.count ?? .max
            #expect(read < 60, "\(position): \(read)")
            await editor.check("typed at \(position)")
        }
    }

    @Test func aTextBeyondTheLimitIsNeitherColouredNorSplit() throws {
        let storage = NSTextStorage(string: "SELECT 1; SELECT 2")
        let text = SQLEditorText(mode: .standard, lengthLimit: 20)
        text.read(storage)
        #expect(text.document?.statements.count == 2)
        func replace(_ range: NSRange, with string: String) {
            storage.replaceCharacters(in: range, with: string)
            text.follow(SQLTextEdit.made(in: storage.mutableString, editedRange: NSRange(location: range.location, length: (string as NSString).length),
                                         changeInLength: (string as NSString).length - range.length), in: storage)
        }
        replace(NSRange(location: 0, length: 0), with: "ab")
        #expect(text.document?.length == 20)
        replace(NSRange(location: 20, length: 0), with: "c")
        #expect(text.document == nil)
        #expect(text.lines.length == 21)
        #expect(text.statement(at: 5) == nil)
        #expect(text.statementRange(at: 5, length: 21) == 0..<21)
        replace(NSRange(location: 0, length: 3), with: "\n")
        #expect(text.document?.units == Array(storage.string.utf16), "and is again once it is shorter")
        #expect(text.lines == SQLLineIndex(storage.string))
        // An edit that does not fit what is known has the text read again.
        text.follow(SQLTextEdit(range: 0..<Int.max, replacementLength: 0), in: storage)
        text.follow(nil, in: storage)
        #expect(text.document?.units == Array(storage.string.utf16))
    }
}

enum SQLIncrementalModes {
    static let all: [SQLLexingMode] = [
        SQLLexingMode(backslashEscapes: false), SQLLexingMode(ansiQuotes: true), SQLLexingMode(backslashEscapes: false, ansiQuotes: true), .standard,
    ]
}

/// SplitMix64: the same edits on every run.
private struct SplitMix: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// An editor whose knowledge of its text can be compared with the text.
@MainActor
private final class FollowedEditor {
    let harness: EditorHarness
    var mode: SQLLexingMode = .standard
    var textView: SQLTextView { harness.textView }
    var text: String { textView.string }
    var length: Int { textView.textStorage?.length ?? 0 }

    init(_ text: String, diagnostics: [SQLDiagnostic] = [], scrolls: Bool = false) {
        harness = EditorHarness(text, diagnostics: diagnostics, scrolls: scrolls)
        harness.coordinator.textChanged()
    }

    func editor(mode: SQLLexingMode) -> SQLEditor {
        var editor = harness.editor
        editor.lexingMode = mode
        return editor
    }

    /// Typed as a whole, without the pairs the editor adds.
    func type(_ string: String, at location: Int) {
        textView.setSelectedRange(NSRange(location: location, length: 0))
        textView.insertText(string + " ", replacementRange: textView.selectedRange())
        textView.deleteBackward(nil)
    }

    /// The tokens, statements and lines are those of the text.
    func checkText(_ when: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let editorText = harness.coordinator.editorText
        let text = self.text
        let tokens = SQLLexer(text, mode: mode).tokens()
        let statements = SQLStatementSplitter.split(text, mode: mode).map(\.range)
        #expect(editorText.document?.units == Array(text.utf16), "text \(when)", sourceLocation: sourceLocation)
        #expect(editorText.document?.tokens == tokens, "tokens \(when)", sourceLocation: sourceLocation)
        #expect(editorText.document?.statements == statements, "statements \(when)", sourceLocation: sourceLocation)
        #expect(editorText.lines == SQLLineIndex(text), "lines \(when)", sourceLocation: sourceLocation)
    }

    /// And what is visible is coloured as if everything were coloured again.
    /// Other tests get their turn on the main actor afterwards.
    func check(_ when: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        checkText(when, sourceLocation: sourceLocation)
        let before = colours()
        harness.coordinator.rehighlight()
        let after = colours()
        let difference: String? = before == after ? nil : Self.difference(before, after)
        #expect(difference == nil, "colours \(when)", sourceLocation: sourceLocation)
        await Task.yield()
    }

    /// The temporary attributes of the visible text: where each run of the same ones starts.
    private func colours() -> [String] {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return [] }
        let glyphs = layoutManager.glyphRange(forBoundingRect: textView.visibleRect, in: container)
        let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let end = min(NSMaxRange(visible), length)
        guard visible.location < end else { return [] }
        let range = NSRange(location: visible.location, length: end - visible.location)
        let keys: [NSAttributedString.Key] = [.foregroundColor, .backgroundColor, .underlineStyle]
        var runs: [String] = []
        var index = range.location
        var last = ""
        while index < end {
            var run = NSRange(location: index, length: 1)
            let attributes = layoutManager.temporaryAttributes(atCharacterIndex: index, longestEffectiveRange: &run, in: range)
            let colours = keys.map { (key: NSAttributedString.Key) -> String in attributes[key].map { "\($0)" } ?? "-" }.joined(separator: "|")
            if colours != last { runs.append("\(index): \(colours)") }
            last = colours
            index = max(index + 1, NSMaxRange(run))
        }
        return runs
    }

    private static func difference(_ before: [String], _ after: [String]) -> String {
        for (index, pair) in zip(before, after).enumerated() where pair.0 != pair.1 { return "run \(index): \(pair.0) instead of \(pair.1)" }
        return "\(before.count) runs instead of \(after.count)"
    }
}

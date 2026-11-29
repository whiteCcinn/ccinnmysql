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

    @Test func typingAndDeleting() {
        let editor = FollowedEditor(Self.script)
        for (position, typed) in [(0, "x"), (10, "'"), (10, "\""), (20, "/*"), (25, ";"), (60, "--"), (61, "\n"), (80, "`")] {
            editor.type(typed, at: position)
            editor.check("typed \(typed) at \(position)")
        }
        for position in [3, 12, 12, 13, 40] {
            editor.textView.setSelectedRange(NSRange(location: position, length: 0))
            editor.textView.deleteBackward(nil)
            editor.check("deleted before \(position)")
        }
        editor.textView.setSelectedRange(NSRange(location: 5, length: 60))
        editor.textView.deleteBackward(nil)
        editor.check("deleted a selection")
        editor.textView.selectAll(nil)
        editor.textView.insertText("", replacementRange: editor.textView.selectedRange())
        editor.check("deleted everything")
        editor.type("SELECT 1; SELECT '名 \u{1F600}'", at: 0)
        editor.check("typed into nothing")
    }

    @Test func undoAndRedo() {
        let editor = FollowedEditor(Self.script)
        for (position, typed) in [(10, "'"), (30, "; SELECT 2;"), (0, "/* x */"), (50, "\n\n")] {
            editor.textView.breakUndoCoalescing()
            editor.type(typed, at: position)
        }
        for step in 0..<4 {
            editor.textView.undoManager?.undo()
            editor.check("undo \(step)")
        }
        #expect(editor.text == Self.script)
        for step in 0..<4 {
            editor.textView.undoManager?.redo()
            editor.check("redo \(step)")
        }
    }

    @Test func pastesAndReplacements() {
        let editor = FollowedEditor(Self.script)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("INSERT INTO t VALUES (1, 'a;b');\r\nSELECT \u{1F600};", forType: .string)
        for position in [0, 30, editor.length] {
            editor.textView.setSelectedRange(NSRange(location: position, length: min(3, editor.length - position)))
            _ = editor.textView.readSelection(from: pasteboard)
            editor.check("pasted at \(position)")
        }
        editor.textView.setSelectedRange(NSRange(location: 0, length: 70))
        editor.textView.toggleComment()
        editor.check("commented")
        let outcome = editor.textView.replace(NSRange(location: 4, length: 20), of: editor.text, with: "x 'y' z", actionName: "Format SQL",
                                              selecting: NSRange(location: 0, length: 0))
        #expect(outcome == .replaced)
        editor.check("replaced")
    }

    /// Several edits in one editing session reach the delegate as their union.
    @Test func editsInSeveralPlacesAtOnce() {
        let editor = FollowedEditor(Self.script)
        guard let storage = editor.textView.textStorage else { return }
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 70, length: 4), with: "'")
        storage.replaceCharacters(in: NSRange(location: 5, length: 0), with: "/* one */ ")
        storage.replaceCharacters(in: NSRange(location: 40, length: 2), with: "")
        storage.endEditing()
        editor.checkText("three edits")
        editor.textView.didChangeText()
        editor.check("three edits")
        storage.beginEditing()
        storage.setAttributedString(NSAttributedString(string: "DELIMITER //\nSELECT 1; x//\n"))
        storage.mutableString.append("DELIMITER ;\nSELECT 2;")
        storage.endEditing()
        editor.checkText("another text")
        editor.textView.didChangeText()
        editor.check("another text")
        storage.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 3))
        editor.check("attributes only")
    }

    /// Marked text changes the storage, and the delegate hears of no change.
    @Test func composing() {
        let editor = FollowedEditor(Self.script)
        editor.textView.setSelectedRange(NSRange(location: 7, length: 0))
        for (marked, replaced) in [("ㄋ", NSNotFound), ("ㄋㄧ", NSNotFound), ("'你", NSNotFound), ("你好;", NSNotFound)] {
            editor.textView.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0),
                                          replacementRange: NSRange(location: replaced, length: 0))
            editor.checkText("composing \(marked)")
        }
        editor.textView.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.check("committed")
        editor.textView.setMarkedText("\"ㄏ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.checkText("composing again")
        editor.textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.textView.unmarkText()
        editor.checkText("called off")
        editor.type("x", at: 3)
        editor.check("typed after it")
    }

    @Test func textsFromTheBinding() {
        let editor = FollowedEditor(Self.script)
        for text in ["SELECT 1; SELECT 2", "", "'", String(repeating: "SELECT 'a;b';\n", count: 6_000), "e\u{301}", "\u{E9}"] {
            editor.harness.text = text
            editor.harness.render()
            #expect(editor.text.utf16.elementsEqual(text.utf16))
            editor.check("given \(text.prefix(20).debugDescription)")
        }
        editor.type("a", at: 0)
        editor.harness.render()
        #expect(editor.text == "a\u{E9}", "what was typed stays")
        #expect(editor.harness.text == "a\u{E9}")
    }

    /// The binding's string is compared once; another one with the same letters is not put in the editor's place.
    @Test func anEqualTextIsNotReplaced() {
        let editor = FollowedEditor(Self.script)
        editor.type("x", at: 0)
        editor.textView.setSelectedRange(NSRange(location: 4, length: 2))
        editor.harness.selection = editor.textView.selectedRange()
        editor.harness.text = String(decoding: Array(editor.text.utf8), as: UTF8.self)
        editor.harness.render()
        #expect(editor.textView.selectedRange() == NSRange(location: 4, length: 2))
        #expect(editor.textView.undoManager?.canUndo == true)
        editor.check("rendered")
    }

    @Test func theModeOfTheSession() {
        let editor = FollowedEditor("SELECT 'C:\\'; SELECT \"a;b\"; x")
        for mode in SQLIncrementalModes.all {
            editor.harness.coordinator.update(from: editor.editor(mode: mode))
            editor.mode = mode
            editor.check("mode \(mode)")
            editor.type("'", at: 9)
            editor.check("typed under \(mode)")
        }
    }

    /// Whatever is done in whatever order.
    @Test(arguments: 0..<6)
    func randomEditing(seed: Int) {
        var generator = SplitMix(seed: UInt64(seed) &* 101 &+ 7)
        let pieces = ["'", "\"", "`", "/*", "*/", "-- ", "\n", ";", " ", "a", "SELECT", "1.5", "x'41'", "@v", "(", "count(", "名", "\u{1F600}", "\r\n", "\nDELIMITER //\n", "//"]
        let editor = FollowedEditor(String(repeating: Self.script, count: 1 + seed * 12))
        for step in 0..<120 {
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
                editor.harness.render()
            default:
                editor.textView.setSelectedRange(range)
                editor.textView.insertText(piece, replacementRange: range)
            }
            editor.check("seed \(seed), step \(step)")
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
    @Test func aKeyReadsLittleOfALongScript() {
        let editor = FollowedEditor(String(repeating: Self.script, count: 600), scrolls: true)
        editor.type("x", at: 4)
        for position in [5, editor.length / 2, editor.length] {
            editor.textView.setSelectedRange(NSRange(location: position, length: 0))
            editor.textView.scrollRangeToVisible(NSRange(location: position, length: 0))
            editor.type("y", at: position)
            let read = editor.harness.coordinator.editorText.document?.lastRead.count ?? .max
            #expect(read < 60, "\(position): \(read)")
            editor.check("typed at \(position)")
        }
    }

    @Test func aTextBeyondTheLimitIsNeitherColouredNorSplit() {
        let limit = SQLEditorText.lengthLimit
        let editor = FollowedEditor(String(repeating: "x", count: limit))
        editor.type("y", at: 0)
        #expect(editor.harness.coordinator.editorText.document == nil)
        #expect(editor.harness.coordinator.editorText.lines.length == limit + 1)
        #expect(editor.harness.coordinator.completionStatementRange(at: 5) == 0..<(limit + 1))
        editor.textView.setSelectedRange(NSRange(location: 0, length: 10))
        editor.textView.deleteBackward(nil)
        #expect(editor.harness.coordinator.editorText.document?.length == limit - 9, "and is again once it is shorter")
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

    init(_ text: String, scrolls: Bool = false) {
        harness = EditorHarness(text, scrolls: scrolls)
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
    func check(_ when: String, sourceLocation: SourceLocation = #_sourceLocation) {
        checkText(when, sourceLocation: sourceLocation)
        let before = colours()
        harness.coordinator.rehighlight()
        let after = colours()
        #expect(before == after, "colours \(when): \(Self.difference(before, after))", sourceLocation: sourceLocation)
    }

    /// The temporary attributes of the visible text, unit by unit.
    private func colours() -> [String] {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return [] }
        let glyphs = layoutManager.glyphRange(forBoundingRect: textView.visibleRect, in: container)
        let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let end = min(NSMaxRange(visible), length)
        guard visible.location < end else { return [] }
        return (visible.location..<end).map { (index: Int) -> String in
            let attributes = layoutManager.temporaryAttributes(atCharacterIndex: index, effectiveRange: nil)
            let keys: [NSAttributedString.Key] = [.foregroundColor, .backgroundColor, .underlineStyle]
            return keys.map { (key: NSAttributedString.Key) -> String in attributes[key].map { "\($0)" } ?? "-" }.joined(separator: "|")
        }
    }

    private static func difference(_ before: [String], _ after: [String]) -> String {
        guard before.count == after.count else { return "\(before.count) and \(after.count) units" }
        guard let index = before.indices.first(where: { before[$0] != after[$0] }) else { return "none" }
        return "at \(index): \(before[index]) instead of \(after[index])"
    }
}

@testable import CcinnMysqlKit
import Foundation
import Observation
import Testing
@testable import CcinnMysql

/// Who is told of a tab's text, and when: once per change, never for none, and without comparing long texts for every key.
@Suite("SQL tab text")
@MainActor
struct SQLTabTextTests {
    @Test func typing() {
        let text = SQLTabText("SELECT 1")
        let observed = Observed { text.value }
        for (position, typed) in [(8, ";"), (9, "\n"), (0, "x")] {
            let edited = (text.value as NSString).replacingCharacters(in: NSRange(location: position, length: 0), with: typed)
            let before = observed.count
            let change = observed.change(of: text, to: edited, edits: [Self.insertion(typed, at: position)])
            #expect(change == [.edited])
            #expect(observed.count == before + 1)
            #expect(text.value == edited)
        }
        #expect(text.position(of: 10) == SQLLineIndex("xSELECT 1;\n").position(of: 10, in: "xSELECT 1;\n" as NSString))
    }

    /// The text view reports a change that is none (attributes, an edit that was called off).
    @Test func aReportWithoutEdits() {
        let text = SQLTabText("SELECT 1")
        let observed = Observed { text.value }
        let change = observed.change(of: text, to: "SELECT 1", edits: [])
        #expect(change == [.edited])
        #expect(observed.count == 0)
        // A text given meanwhile is not taken back by it.
        observed.change(of: text, to: "SELECT 2", edits: nil)
        observed.change(of: text, to: "SELECT 1", edits: [])
        #expect(text.value == "SELECT 2")
        #expect(observed.count == 1)
    }

    @Test func aReplacementByAnEqualText() {
        let text = SQLTabText(String(repeating: "SELECT 1;\n", count: 100))
        let observed = Observed { text.value }
        let change = observed.change(of: text, to: String(decoding: Array(text.value.utf8), as: UTF8.self), edits: nil)
        #expect(change == [.replaced], "what depends on the text is done again")
        #expect(observed.count == 0)
    }

    @Test func aReplacementByADifferentText() {
        let text = SQLTabText("SELECT 1")
        let observed = Observed { text.value }
        #expect(observed.change(of: text, to: "SELECT 2\nFROM t", edits: nil) == [.replaced])
        #expect(observed.count == 1)
        #expect(text.position(of: 9).line == 2)
        // Letters that look alike, with other offsets.
        observed.change(of: text, to: "\u{E9}", edits: nil)
        #expect(observed.change(of: text, to: "e\u{301}", edits: nil) == [.replaced])
        #expect(observed.count == 3)
        #expect(Array(text.value.utf16) == [0x65, 0x301])
    }

    /// Between an edit and the next change that is none, the flag of the first must not linger.
    @Test func aReplacementAfterAnEdit() {
        let text = SQLTabText("a")
        let observed = Observed { text.value }
        #expect(observed.change(of: text, to: "ab", edits: [Self.insertion("b", at: 1)]) == [.edited])
        #expect(observed.change(of: text, to: "c", edits: nil) == [.replaced])
        #expect(observed.count == 2)
    }

    @Test func anEditThatCannotBeFollowedHasTheLinesCountedAgain() {
        let text = SQLTabText("a\nb")
        let observed = Observed { text.value }
        observed.change(of: text, to: "a\nb\nc\nd", edits: [SQLTextEdit(range: 0..<Int.max, replacementLength: 0), Self.insertion("x", at: 0)])
        #expect(text.position(of: 6).line == 4)
        #expect(observed.count == 1)
    }

    /// What follows a change finds the new text, and those who observe it have been told that it changes.
    @Test func theOrderOfThings() {
        let text = SQLTabText("a")
        var events: [String] = []
        withObservationTracking({ _ = text.value }, onChange: { MainActor.assumeIsolated { events.append("told of \(text.value)") } })
        text.set("b") { (_: SQLTabText.Change) -> Void in events.append("follows \(text.value)") }
        #expect(events == ["told of a", "follows b"])
    }

    private static func insertion(_ string: String, at position: Int) -> SQLTextEdit {
        let breaks: [Int] = string.utf16.enumerated().filter { $0.element == 0x0A }.map(\.offset)
        return SQLTextEdit(range: position..<position, replacementLength: string.utf16.count, insertedLineBreaks: breaks)
    }
}

/// Counts what the observers of a value are told.
@MainActor
private final class Observed {
    private(set) var count = 0
    private var isObserving = false
    private let read: @MainActor () -> String

    init(_ read: @escaping @MainActor () -> String) {
        self.read = read
        observe()
    }

    /// An observation ends with the first change it is told of.
    private func observe() {
        guard !isObserving else { return }
        isObserving = true
        withObservationTracking({ _ = read() }, onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.count += 1
                self?.isObserving = false
            }
        })
    }

    /// Sets the text, as the editor does when there are `edits`; what followed.
    @discardableResult
    func change(of text: SQLTabText, to value: String, edits: [SQLTextEdit]?) -> [SQLTabText.Change] {
        if let edits { text.editorDidEdit(edits) }
        var changes: [SQLTabText.Change] = []
        text.set(value) { (change: SQLTabText.Change) -> Void in changes.append(change) }
        observe()
        return changes
    }
}

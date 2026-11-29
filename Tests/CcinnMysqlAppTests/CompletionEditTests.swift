import AppKit
import CcinnMysqlKit
import Testing
@testable import CcinnMysql

// What accepting an item does to the text, without an editor.
@Suite("Completion edit")
struct CompletionEditTests {
    /// The text and caret (`|`) after accepting `item` for the name between `[` and `]` in `marked`.
    private func accepting(_ item: CompletionItem, in marked: String) -> String? {
        let open = (marked as NSString).range(of: "[").location
        let text = marked.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "") as NSString
        let close = (marked as NSString).range(of: "]").location - 1
        guard let edit = CompletionEdit(accepting: item, replacing: open..<close, in: text) else { return nil }
        let result = text.replacingCharacters(in: edit.range, with: edit.replacement) as NSString
        return result.replacingCharacters(in: NSRange(location: edit.caret, length: 0), with: "|")
    }

    @Test func theNameIsReplacedAndTheCaretGoesToItsEnd() {
        #expect(accepting(completionItem("orders"), in: "select * from [ord] where") == "select * from orders| where")
    }

    @Test func theCaretGoesWhereTheItemSays() {
        #expect(accepting(completionItem("COUNT", .function, insert: "COUNT()", caretOffset: 6), in: "select [cou]") == "select COUNT(|)")
        #expect(accepting(completionItem("x", insert: "x()", caretOffset: 99), in: "[x]") == "x()|", "never past the inserted text")
        #expect(accepting(completionItem("x", insert: "x()", caretOffset: -4), in: "[x]") == "|x()", "nor before it")
    }

    // Engines before the one that writes the parentheses end a function's text with `(`.
    @Test func anOldStyleFunctionGetsItsClosingParenthesis() {
        #expect(accepting(completionItem("COUNT", .function, insert: "COUNT("), in: "select [cou] from t") == "select COUNT(|) from t")
    }

    @Test func parenthesesAlreadyThereAreNotDoubled() {
        let count = completionItem("COUNT", .function, insert: "COUNT()", caretOffset: 6)
        #expect(accepting(count, in: "select [cou](x)") == "select COUNT(|x)")
        #expect(accepting(completionItem("COUNT", .function, insert: "COUNT("), in: "select [cou](x)") == "select COUNT(|x)")
        #expect(accepting(completionItem("NOW", .function, insert: "NOW()"), in: "select [no]()") == "select NOW()|")
    }

    @Test func aTrailingSpaceIsAppendedUnlessThereIsOne() {
        let from = completionItem("FROM", .keyword, trailingSpace: true)
        #expect(accepting(from, in: "select * [fr]") == "select * FROM |")
        #expect(accepting(from, in: "select * [fr] t") == "select * FROM |t", "moved over, not doubled")
        #expect(accepting(from, in: "select * [fr]\tt") == "select * FROM\t|t")
        #expect(accepting(from, in: "select * [fr])") == "select * FROM |)")
        // A line end is not a space to move over: the next name goes on this line.
        #expect(accepting(from, in: "select * [fr]\nselect 2") == "select * FROM |\nselect 2")
    }

    @Test func aTrailingSpaceDoesNotMoveACaretInsideTheText() {
        let item = completionItem("IN", .keyword, insert: "IN ()", caretOffset: 4, trailingSpace: true)
        #expect(accepting(item, in: "where id [i]") == "where id IN (|) ")
        #expect(accepting(item, in: "where id [i] and") == "where id IN (|) and")
    }

    @Test func emptyAndSupplementaryTextIsMeasuredInUTF16() {
        #expect(accepting(completionItem("\u{1F600}t", insert: "`\u{1F600}t`"), in: "from [x]") == "from `\u{1F600}t`|")
        #expect(accepting(completionItem(""), in: "from []") == "from |")
    }

    @Test func aRangeOutsideTheTextIsRefused() {
        let text = "select" as NSString
        #expect(CompletionEdit(accepting: completionItem("x"), replacing: 4..<9, in: text) == nil)
        #expect(CompletionEdit(accepting: completionItem("x"), replacing: -2..<3, in: text) == nil)
        #expect(CompletionEdit(accepting: completionItem("x"), replacing: 3..<Int.max, in: text) == nil)
    }

    @Test func anEditThatChangesNothingSaysSo() {
        let text = "select * from orders" as NSString
        let typed = CompletionEdit(accepting: completionItem("orders"), replacing: 14..<20, in: text)
        #expect(typed?.changes(text, caret: 20) == false)
        #expect(typed?.changes(text, caret: 17) == true, "the caret moves")
        let spaced = CompletionEdit(accepting: completionItem("orders", trailingSpace: true), replacing: 14..<20, in: text)
        #expect(spaced?.changes(text, caret: 20) == true)
        let otherCase = CompletionEdit(accepting: completionItem("Orders"), replacing: 14..<20, in: text)
        #expect(otherCase?.changes(text, caret: 20) == true)
    }
}

// The rows of the list and which one is selected, without a window.
@Suite("Completion list")
struct CompletionListTests {
    private let names = ["a", "b", "c"].map { completionItem($0) }

    private func list(_ items: [CompletionItem], selecting initial: CompletionList.InitialSelection = .first) -> CompletionList {
        var list = CompletionList()
        list.update(items: items, prefix: "", selecting: initial)
        return list
    }

    @Test func arrowsWrapAround() {
        var list = list(names)
        list.moveSelection(by: -1, wrapping: true)
        #expect(list.selectedItem?.label == "c")
        list.moveSelection(by: 1, wrapping: true)
        #expect(list.selectedItem?.label == "a")
    }

    @Test func pagesStopAtTheEnds() {
        var list = list(names)
        list.moveSelection(by: 8, wrapping: false)
        #expect(list.selectedItem?.label == "c")
        list.moveSelection(by: -8, wrapping: false)
        #expect(list.selectedItem?.label == "a")
    }

    @Test func aListWithNothingSelectedIsEnteredAtItsEnds() {
        for (delta, label) in [(1, "a"), (-1, "c"), (8, "a"), (-8, "c")] {
            var list = list(names, selecting: .none)
            #expect(list.selectedItem == nil)
            list.moveSelection(by: delta, wrapping: abs(delta) == 1)
            #expect(list.selectedItem?.label == label, "\(delta)")
        }
    }

    @Test func anEmptyListHasNoSelection() {
        var list = list([])
        #expect(list.selectedIndex == nil)
        list.moveSelection(by: 1, wrapping: true)
        list.select(0)
        #expect(list.selectedItem == nil)
        list.moveSelection(by: .min, wrapping: false)
        list.moveSelection(by: .max, wrapping: true)
        #expect(list.selectedItem == nil)
    }

    @Test func extremeMovesNeverTrap() {
        var list = list(names)
        list.moveSelection(by: .max, wrapping: true)
        list.moveSelection(by: .min, wrapping: true)
        list.moveSelection(by: .max, wrapping: false)
        #expect(list.selectedItem?.label == "c")
        list.moveSelection(by: .min, wrapping: false)
        #expect(list.selectedItem?.label == "a")
    }

    @Test func aMovedSelectionSurvivesAnotherAnswerForTheSameLetters() {
        var list = list(names)
        list.moveSelection(by: 1, wrapping: true)
        list.update(items: ["z", "a", "b"].map { completionItem($0) }, prefix: "", selecting: .first)
        #expect(list.selectedItem?.label == "b")
        list.update(items: names, prefix: "q", selecting: .first)
        #expect(list.selectedItem?.label == "a", "other letters start at the best match")
    }

    @Test func anUnmovedSelectionFollowsTheBestMatchUnlessItIsToBeKept() {
        var list = list(names)
        let wider = ["z", "a", "b"].map { completionItem($0) }
        list.update(items: wider, prefix: "", selecting: .first, keepingSelection: true)
        #expect(list.selectedItem?.label == "a")
        list.update(items: names.reversed(), prefix: "", selecting: .first)
        #expect(list.selectedItem?.label == "c")
        // Found again by name when its detail changed (a wider search names the database).
        list.update(items: [completionItem("z"), completionItem("c", detail: "shop")], prefix: "", selecting: .first, keepingSelection: true)
        #expect(list.selectedItem?.label == "c")
    }
}

// Where the list goes, without a screen.
@Suite("Completion placement")
struct CompletionPlacementTests {
    private let screen = NSRect(x: 0, y: 0, width: 1_000, height: 800)

    @Test func belowTheNameWhenThereIsRoom() throws {
        var placement = CompletionPlacement()
        let anchor = NSRect(x: 300, y: 500, width: 0, height: 16)
        let framePlaced = placement.frame(for: NSSize(width: 400, height: 200), at: anchor, in: screen)
        let frame = try #require(framePlaced)
        #expect(frame.maxY == anchor.minY - CompletionPlacement.gap)
        #expect(frame.size == NSSize(width: 400, height: 200))
        #expect(frame.minX == anchor.minX - CompletionPlacement.labelInset, "labels line up with the typed name")
    }

    /// The frames of a list that opens with nine rows, narrows to one and widens again (Backspace), at `anchor`.
    private func narrowedAndWidened(at anchor: NSRect) throws -> (opened: NSRect, narrowed: NSRect, widened: NSRect) {
        var placement = CompletionPlacement()
        let nine = NSSize(width: 500, height: 226)
        let opened = placement.frame(for: nine, at: anchor, in: screen)
        let narrowed = placement.frame(for: NSSize(width: 320, height: 34), at: anchor, in: screen)
        let widened = placement.frame(for: nine, at: anchor, in: screen)
        return (try #require(opened), try #require(narrowed), try #require(widened))
    }

    @Test func belowTheLineTheTopEdgeStaysWhileTheHeightFitsTheRows() throws {
        let anchor = NSRect(x: 300, y: 500, width: 0, height: 16)
        let frames = try narrowedAndWidened(at: anchor)
        #expect(frames.opened.maxY == anchor.minY - CompletionPlacement.gap)
        #expect(frames.narrowed.height == 34)
        #expect(frames.narrowed.maxY == frames.opened.maxY)
        #expect(frames.widened == frames.opened)
    }

    @Test func aboveTheLineTheBottomEdgeStaysAndTheListNeverFlips() throws {
        let anchor = NSRect(x: 300, y: 100, width: 0, height: 16)
        let frames = try narrowedAndWidened(at: anchor)
        #expect(frames.opened.minY == anchor.maxY + CompletionPlacement.gap, "no room for nine rows below")
        #expect(frames.narrowed.height == 34, "one row would fit below, but the list stays above")
        #expect(frames.narrowed.minY == frames.opened.minY)
        #expect(frames.widened == frames.opened)
    }

    @Test func theWidthOnlyGrowsWhileOneNameIsTyped() throws {
        for y in [100.0, 500] {
            let frames = try narrowedAndWidened(at: NSRect(x: 300, y: y, width: 0, height: 16))
            #expect(frames.narrowed.width == 500)
            #expect(frames.narrowed.minX == frames.opened.minX)
        }
        var placement = CompletionPlacement()
        let anchor = NSRect(x: 300, y: 600, width: 0, height: 16)
        _ = placement.frame(for: NSSize(width: 350, height: 60), at: anchor, in: screen)
        let grown = placement.frame(for: NSSize(width: 500, height: 220), at: anchor, in: screen)
        #expect(grown?.size == NSSize(width: 500, height: 220))
        placement = CompletionPlacement()
        let reopened = placement.frame(for: NSSize(width: 350, height: 60), at: anchor, in: screen)
        #expect(reopened?.size == NSSize(width: 350, height: 60), "the next name starts over")
    }

    // Opened with one row right above the screen's edge: the side stays, the rows that do not fit scroll.
    @Test func aListThatWidensAtAScreenEdgeKeepsItsSideAndGetsTheRoomThereIs() throws {
        for (y, below) in [(100.0, true), (700, false)] {
            let anchor = NSRect(x: 300, y: y, width: 0, height: 16)
            var placement = CompletionPlacement()
            // A screen with no more room on the other side, so that the short list opens towards the near edge.
            let near = below ? NSRect(x: 0, y: 0, width: 1_000, height: 180) : NSRect(x: 0, y: 640, width: 1_000, height: 160)
            let openedPlaced = placement.frame(for: NSSize(width: 400, height: 34), at: anchor, in: near)
            let widenedPlaced = placement.frame(for: NSSize(width: 400, height: 226), at: anchor, in: near)
            let opened = try #require(openedPlaced)
            let widened = try #require(widenedPlaced)
            #expect(near.contains(widened))
            #expect(widened.height < 226)
            #expect(widened.maxY == opened.maxY, "\(y): the list is below its line here, and its top edge stays")
            let narrowed = placement.frame(for: NSSize(width: 400, height: 34), at: anchor, in: near)
            #expect(narrowed == opened)
        }
    }

    @Test func staysOnTheScreen() throws {
        for x in [-50.0, 5, 990, 2_000] {
            var placement = CompletionPlacement()
            let framePlaced = placement.frame(for: NSSize(width: 640, height: 240), at: NSRect(x: x, y: 400, width: 0, height: 16), in: screen)
            let frame = try #require(framePlaced)
            #expect(screen.contains(frame), "\(x)")
        }
        var tiny = CompletionPlacement()
        let small = NSRect(x: 0, y: 0, width: 300, height: 120)
        let framePlaced = tiny.frame(for: NSSize(width: 640, height: 240), at: NSRect(x: 100, y: 60, width: 0, height: 16), in: small)
        let frame = try #require(framePlaced)
        #expect(frame.width == 300)
        #expect(small.contains(frame))
    }

    @Test func aPlaceThatIsNoPlaceIsRefused() {
        var placement = CompletionPlacement()
        let size = NSSize(width: 400, height: 200)
        for anchor in [NSRect(x: CGFloat.nan, y: 0, width: 0, height: 0), NSRect(x: CGFloat.infinity, y: 0, width: 0, height: 0), NSRect.null] {
            let frame = placement.frame(for: size, at: anchor, in: screen)
            #expect(frame == nil)
        }
    }
}

// Whether the rest of the line agrees with where a quoted name is said to end.
@Suite("Quoted name end")
struct QuotedNameEndTests {
    /// `[` and `]` around the range, `|` at the cursor.
    private func isInDoubt(_ marked: String) -> Bool {
        var text = marked
        var offsets: [Int] = []
        for mark in ["[", "|", "]"] {
            let location = (text as NSString).range(of: mark).location
            offsets.append(location)
            text = (text as NSString).replacingCharacters(in: NSRange(location: location, length: 1), with: "")
        }
        // Every mark removed so far stood before the next one.
        return QuotedNameEnd.isInDoubt(offsets[0]..<offsets[2], cursor: offsets[1], in: text as NSString)
    }

    @Test(arguments: ["[`ord|ers`]", "[`|`] o", "[`o|x`] o JOIN `c` c", "[`o x|y z`] o JOIN `c` c", "[`o`|]", "[`ord|`] WHERE a = '`'",
                      "[`ord|ers`] o JOIN `c", "[`o x|`] WHERE a = '`' AND b = '`'", "[`a``b|c`] o", "[`or|ders] o", "[`or|ders] o JOIN `c` c",
                      "[`or|] WHERE a = '`'", "[`or|ders] o\nJOIN `c", "[`o|x`] WHERE a = 'open", "[\"o|x\"] o"])
    func aNameWhoseLineReadsOnIsCertain(_ marked: String) {
        #expect(!isInDoubt(marked))
    }

    @Test(arguments: ["[`o x|]` WHERE a = '`'", "[`o|x] y` WHERE a = '`'", "[`or|ders o WHERE a = '`]'", "[`or|ders o -- it`]s", "[`o x|]` o JOIN `c"])
    func aNameWhoseLineDoesNotIsInDoubt(_ marked: String) {
        #expect(isInDoubt(marked))
    }

    @Test func rangesThatAreNoQuotedNameAtTheCursorAreNotInDoubt() {
        let text = "`ab` '" as NSString
        for (range, cursor) in [(0..<99, 2), (-3..<2, 1), (0..<0, 0), (1..<3, 1), (0..<2, 4), (0..<4, 99), (6..<6, 6)] {
            #expect(!QuotedNameEnd.isInDoubt(range, cursor: cursor, in: text))
        }
        // Whatever the range and the cursor, nothing traps.
        for soup in ["`a'\\`\"--`\n`", "\u{1F600}`\u{1F600}'`", "``", "/*`", ""] {
            let units = soup as NSString
            for lower in -1...(units.length + 1) {
                for upper in lower...(units.length + 2) {
                    for cursor in -1...(units.length + 2) { _ = QuotedNameEnd.isInDoubt(lower..<upper, cursor: cursor, in: units) }
                }
            }
        }
        let long = ("`a b" + String(repeating: "x", count: 30_000) + "'`") as NSString
        #expect(!QuotedNameEnd.isInDoubt(0..<long.length, cursor: 2, in: long), "too long a line is not read")
    }
}

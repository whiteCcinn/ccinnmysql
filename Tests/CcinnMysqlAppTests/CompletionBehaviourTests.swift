import AppKit
@testable import CcinnMysqlKit
import Testing
@testable import CcinnMysql

/// When the list opens, what the keys do while it is open and what accepting an item does, in an editor whose provider
/// answers as each test says. In the popup's serialized suite: an event one test sends is seen by every open list.
extension CompletionPopupTests {
    static let keywords = [completionItem("SELECT", .keyword, trailingSpace: true), completionItem("SET", .keyword, trailingSpace: true),
                           completionItem("SHOW", .keyword, trailingSpace: true)]
    /// In the order they are listed before anything is typed.
    static let tables = ["customers", "order_items", "orders"].map { completionItem($0) }

    /// How the list opens after `FROM ` and the like, as the engine answers.
    nonisolated private static func likeTheEngine(_ before: String) -> CompletionAutoOpen {
        if before.hasSuffix("from ") || before.hasSuffix("from `") { return .immediately }
        return before.hasSuffix("orders ") || before.hasSuffix("in (") ? .softly : .whenTyping
    }

    private func editor(_ text: String, _ items: [CompletionItem] = tables,
                        autoOpen: @escaping (String) -> CompletionAutoOpen = likeTheEngine) -> (EditorHarness, ScriptedProvider) {
        let script = ScriptedProvider(items, autoOpen: autoOpen)
        let harness = EditorHarness(text, completionProvider: script.provider)
        harness.placeCaretAtEnd()
        return (harness, script)
    }

    private func insertNewline() -> Selector { #selector(NSResponder.insertNewline(_:)) }

    // MARK: The answer within the key event

    @Test func theListIsOpenWhenTheKeyEventReturns() {
        let (harness, script) = editor("select * from x ")
        harness.typeAtCaret("o")
        #expect(harness.listedLabels == ["orders", "order_items"])
        #expect(harness.panel?.isVisible == true)
        harness.typeAtCaret("rder_")
        #expect(harness.listedLabels == ["order_items"])
        #expect(script.requests.count == 1, "the name is asked for once")
    }

    @Test func theOpenListIsReplacedWithoutClosingBetweenTwoNames() throws {
        let (harness, _) = editor("select ", Self.tables, autoOpen: { _ in .immediately })
        harness.typeAtCaret("o")
        let panel = try #require(harness.panel)
        nonisolated(unsafe) var changes: [Bool] = []
        let observation = panel.observe(\.isVisible, options: [.new]) { _, change in changes.append(change.newValue ?? false) }
        defer { observation.invalidate() }
        harness.typeAtCaret(" c(o,o.c")
        #expect(harness.panel === panel)
        #expect(changes.allSatisfy { $0 }, "the panel never closed: \(changes)")
        harness.typeAtCaret(";")
        #expect(harness.panel == nil)
    }

    @Test func theOldListClosesWhileTheNextAnswerIsOnItsWay() {
        let (harness, script) = editor("select * from ")
        harness.typeAtCaret("o")
        script.isHeld = true
        script.autoOpen = { _ in .immediately }
        harness.typeAtCaret(" ")
        #expect(harness.panel == nil)
        script.answer(1)
        #expect(harness.listedLabels?.count == 3)
    }

    // The scroll that brings the caret back into view belongs to the key; it must not close the list that key opened.
    @Test func typingThatScrollsTheEditorStillOpensTheList() throws {
        let script = ScriptedProvider(Self.tables)
        let text = String(repeating: "-- line\n", count: 80) + "select "
        let harness = EditorHarness(text, completionProvider: script.provider, scrolls: true, height: 120)
        harness.placeCaretAtEnd()
        harness.textView.scroll(.zero)
        let top = try #require(harness.scrollView).contentView.bounds.minY
        harness.typeAtCaret("o")
        #expect(harness.scrollView?.contentView.bounds.minY != top, "the key scrolled")
        #expect(harness.listedLabels == ["orders", "order_items"])
        harness.textView.scroll(.zero)
        #expect(harness.panel == nil, "any other scroll closes it")
    }

    // MARK: Opening

    @Test(arguments: ["o", "订", "é", "_o", "cus"])
    func nameCharactersOpenTheList(_ typed: String) {
        let (harness, script) = editor("select ", [completionItem("订单"), completionItem("école"), completionItem("_order"), completionItem("customers")])
        harness.textView.insertText(typed, replacementRange: harness.textView.selectedRange())
        #expect(script.invocations == [0])
        #expect(harness.panel != nil, "\(typed)")
    }

    @Test(arguments: ["sel", "订单"])
    func aCommittedCompositionOpensTheList(_ committed: String) {
        let (harness, script) = editor("", Self.keywords + [completionItem("订单明细")])
        let none = NSRange(location: NSNotFound, length: 0)
        harness.textView.setMarkedText("s", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        harness.textView.setMarkedText("se", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        #expect(script.requests.isEmpty, "nothing is asked while the input method composes")
        harness.textView.insertText(NSAttributedString(string: committed), replacementRange: none)
        #expect(harness.textView.string == committed)
        #expect(harness.listedLabels?.count == 1)
    }

    @Test func committedPunctuationOpensNothing() {
        let (harness, script) = editor("select", Self.tables, autoOpen: { _ in .immediately })
        for committed in ["，", "（）", "select *", "a b", "\u{3000}"] {
            harness.textView.insertText(committed, replacementRange: harness.textView.selectedRange())
            #expect(harness.panel == nil, "\(committed)")
        }
        #expect(script.requests.isEmpty)
    }

    @Test func composingClosesTheList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        #expect(harness.panel != nil)
        harness.textView.setMarkedText("r", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(harness.panel == nil)
        #expect(harness.textView.hasMarkedText())
        harness.textView.insertText("rd", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(harness.listedLabels == ["orders", "order_items"], "the commit continues the name")
    }

    @Test(arguments: ["o", "orders", ".", " ", "select o"])
    func aPasteNeverOpensTheList(_ pasted: String) {
        let (harness, script) = editor("select * from x", Self.tables, autoOpen: { _ in .immediately })
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString(pasted, forType: .string)
        #expect(harness.textView.readSelection(from: pasteboard, type: .string))
        #expect(harness.textView.string == "select * from x" + pasted)
        #expect(harness.panel == nil)
        #expect(script.requests.isEmpty)
    }

    @Test func aPasteClosesTheOpenList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("r", forType: .string)
        _ = harness.textView.readSelection(from: pasteboard, type: .string)
        #expect(harness.panel == nil)
    }

    @Test func aBackQuotePairOpensTheListWhateverThePosition() {
        let (harness, script) = editor("select ")
        harness.typeAtCaret("`")
        #expect(harness.textView.string == "select ``")
        #expect(script.invocations == [0])
        #expect(harness.listedLabels?.count == 3)
        harness.typeAtCaret("ord")
        #expect(harness.listedLabels == ["orders", "order_items"])
        harness.typeAtCaret("`")
        #expect(harness.textView.string == "select `ord`", "the closing back-quote is typed over")
        #expect(harness.panel == nil)
    }

    private static let shop = SchemaSnapshot(
        currentDatabase: "shop", databases: ["shop"],
        objectsByDatabase: ["shop": ["customers", "order items", "order_items", "orders"].map { SchemaSnapshot.ObjectEntry(name: $0, kind: .table) }])

    /// An editor whose engine answers within the key event, with the caret at `|`.
    private func engineEditor(_ marked: String) -> EditorHarness {
        let caret = (marked as NSString).range(of: "|").location
        let provider: CompletionProvider = { request, deliver in
            deliver(CompletionEngine.complete(request, schema: Self.shop))
            return nil
        }
        let harness = EditorHarness(marked.replacingOccurrences(of: "|", with: ""), completionProvider: provider)
        harness.placeCaret(caret)
        return harness
    }

    // A back-quote opens a quoted name that runs to the next one on the line: a list there would replace all that text.
    @Test(arguments: ["SELECT * FROM |orders o JOIN `customers` c", "SELECT * FROM |orders o JOIN `customers` c JOIN `orders` x",
                      "SELECT * FROM |orders", "SELECT * FROM |orders o\nJOIN `customers` c", "SELECT * FROM orders| o"])
    func aBackQuoteWithoutItsPairOpensNothing(_ marked: String) {
        for selector in [insertNewline(), #selector(NSResponder.insertTab(_:))] {
            let harness = engineEditor(marked)
            let text = harness.textView.string
            let caret = harness.caret
            harness.typeAtCaret("`")
            #expect(harness.caret == caret + 1)
            #expect(harness.panel == nil)
            harness.press(selector)
            let typed = harness.textView.string as NSString
            #expect(typed.substring(to: caret + 1) == (text as NSString).substring(to: caret) + "`")
            #expect(typed.hasSuffix((text as NSString).substring(from: caret)), "nothing after the caret is gone: \(typed)")
        }
    }

    /// What Tab makes of `typed` at `|` in `marked`; `nil` when no list is open.
    private func accepting(_ typed: String, at marked: String) -> String? {
        let harness = engineEditor(marked)
        harness.typeAtCaret(typed)
        guard harness.panel != nil else { return nil }
        harness.press(#selector(NSResponder.insertTab(_:)))
        return harness.textView.string
    }

    // The engine takes a quote without a closing one for an open name: only the letters typed are replaced.
    @Test func anOpenQuotedNameReplacesItsLettersOnlyWhateverFollowsOnItsLine() {
        #expect(accepting("`cus", at: "SELECT * FROM |orders o JOIN `customers` c") == "SELECT * FROM `customers` o JOIN `customers` c")
        #expect(accepting("`cus", at: "SELECT * FROM |orders o JOIN `customers` c JOIN `orders` x")
            == "SELECT * FROM `customers` o JOIN `customers` c JOIN `orders` x")
        #expect(accepting("ord", at: "SELECT * FROM `| WHERE id = 1 AND `city` = 2") == "SELECT * FROM `orders` WHERE id = 1 AND `city` = 2")
        #expect(accepting("`cus", at: "SELECT '`' FROM |orders o JOIN `customers` c") == "SELECT '`' FROM `customers` o JOIN `customers` c")
    }

    // A quote in a string or a comment is no quote of a name: a closed name is replaced up to its own.
    @Test func aQuoteInAStringLeavesAClosedNameAlone() {
        #expect(accepting("`ord", at: "SELECT * FROM | o WHERE a = '`'") == "SELECT * FROM `orders` o WHERE a = '`'")
        #expect(accepting("rd", at: "SELECT * FROM `o|x` o WHERE a = '`'") == "SELECT * FROM `orders` o WHERE a = '`'")
        #expect(accepting("ord", at: "SELECT * FROM `|` o JOIN `customers c") == "SELECT * FROM `orders` o JOIN `customers c")
        #expect(accepting("order i", at: "SELECT * FROM `|` o WHERE a = '`' AND b = '`'") == "SELECT * FROM `order items` o WHERE a = '`' AND b = '`'")
    }

    // A stray quote (in a string, in a comment, of an open name) neither ends the name nor takes part of it; where the
    // line reads two ways, nothing is listed.
    @Test func aStrayQuoteNeverEatsTextAroundTheName() {
        #expect(accepting("`order i", at: "SELECT * FROM | o WHERE a = '`'") == "SELECT * FROM `order items` o WHERE a = '`'")
        #expect(accepting("`order i", at: "SELECT * FROM | o -- it`s") == "SELECT * FROM `order items` o -- it`s")
        #expect(accepting("`order i", at: "SELECT * FROM | o JOIN `customers c") == nil)
        #expect(accepting("order item", at: "SELECT * FROM `|x wide` o WHERE a = '`'") == nil)
        #expect(accepting("r", at: "SELECT * FROM `o|der items` o WHERE a = '`'") == "SELECT * FROM `orders` o WHERE a = '`'")
        #expect(accepting("`or", at: "SELECT * FROM |orders o WHERE a = '`'") == "SELECT * FROM `orders` o WHERE a = '`'")
        #expect(accepting("`or", at: "SELECT * FROM |orders o WHERE a = 1 -- it`s") == "SELECT * FROM `orders` o WHERE a = 1 -- it`s")
    }

    @Test func aQuotedNameWithoutAClosingQuoteOnItsLineReplacesItsLettersOnly() {
        let harness = engineEditor("SELECT * FROM |orders o\nJOIN `customers` c")
        harness.typeAtCaret("`cus")
        #expect(harness.listedLabels == ["customers"])
        harness.press(#selector(NSResponder.insertTab(_:)))
        #expect(harness.textView.string == "SELECT * FROM `customers` o\nJOIN `customers` c")
    }

    @Test func aClosedQuotedNameBeforeAnotherOneIsReplacedInItsQuotes() {
        let paired = engineEditor("SELECT * FROM | o JOIN `customers` c")
        paired.typeAtCaret("`")
        #expect(paired.textView.string == "SELECT * FROM `` o JOIN `customers` c")
        paired.typeAtCaret("order_i")
        #expect(paired.listedLabels == ["order_items"])
        paired.press(#selector(NSResponder.insertTab(_:)))
        #expect(paired.textView.string == "SELECT * FROM `order_items` o JOIN `customers` c")
        let inside = engineEditor("SELECT * FROM `o|x` o JOIN `customers` c")
        inside.typeAtCaret("rder_")
        inside.press(#selector(NSResponder.insertTab(_:)))
        #expect(inside.textView.string == "SELECT * FROM `order_items` o JOIN `customers` c")
    }

    @Test func everythingBetweenBackQuotesNarrowsTheList() {
        for held in [false, true] {
            let (harness, script) = editor("select ", [completionItem("order items"), completionItem("order.(old)"), completionItem("orders")])
            script.isHeld = held
            harness.typeAtCaret("`order")
            harness.typeAtCaret(" ")
            script.answer(0)
            #expect(harness.listedLabels == ["order items"])
            harness.textView.deleteBackward(nil)
            harness.typeAtCaret(".(")
            #expect(harness.textView.string == "select `order.()`")
            #expect(harness.listedLabels == ["order.(old)"])
            #expect(script.requests.count == 1)
        }
    }

    @Test func aDotAlwaysOpensTheList() {
        let (harness, script) = editor("select shop", autoOpen: { _ in .whenTyping })
        harness.typeAtCaret(".")
        #expect(script.invocations == [1])
        #expect(harness.listedLabels?.count == 3)
        #expect(harness.selectedLabel == "customers")
    }

    @Test func spaceCommaAndParenthesisOpenWhatTheAnswerSays() {
        let cases: [(String, String, CompletionAutoOpen)] = [(" ", "select", .whenTyping), (" ", "select", .softly), (" ", "from", .immediately),
                                                             ("(", "where id in ", .whenTyping), ("(", "where id in ", .softly), ("(", "t ", .immediately),
                                                             (",", "insert t (a", .whenTyping), (",", "insert t (a", .softly), (",", "from t", .immediately)]
        for (typed, text, autoOpen) in cases {
            let (harness, script) = editor(text, Self.tables, autoOpen: { _ in autoOpen })
            harness.typeAtCaret(typed)
            #expect(script.invocations == [0], "\(typed) asks")
            #expect((harness.panel != nil) == (autoOpen != .whenTyping), "\(text)\(typed) \(autoOpen)")
            #expect(harness.selectedLabel == (autoOpen == .immediately ? "customers" : nil), "\(text)\(typed) \(autoOpen)")
        }
    }

    @Test func aParenthesisInsertedWithItsCloserAsksBetweenThem() {
        let (harness, script) = editor("where id in ")
        harness.typeAtCaret("(")
        #expect(harness.textView.string == "where id in ()")
        #expect(script.requests.map(\.cursor) == [13])
        #expect(harness.panel != nil)
        #expect(harness.selectedLabel == nil)
        harness.textView.deleteBackward(nil)
        #expect(harness.textView.string == "where id in ")
        #expect(harness.panel == nil)
    }

    // The list would replace the name that is already there.
    @Test func aSpaceParenthesisOrCommaRightBeforeANameOpensNothing() {
        for typed in [" ", "(", ","] {
            let (harness, script) = editor("select * from orders", Self.tables, autoOpen: { _ in .immediately })
            harness.placeCaret(14)
            harness.typeAtCaret(typed)
            #expect(script.requests.isEmpty, "\(typed)")
            #expect(harness.panel == nil, "\(typed)")
        }
    }

    @Test func newlineAndTabOpenNothing() {
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:))] {
            let (harness, script) = editor("select *\nfrom", Self.tables, autoOpen: { _ in .immediately })
            harness.press(selector)
            #expect(harness.textView.string != "select *\nfrom")
            #expect(script.requests.isEmpty)
            #expect(harness.panel == nil)
        }
    }

    @Test func quotesAndOperatorsOpenNothing() {
        for typed in ["'", "\"", "=", ";", ")", "*", "+", "@"] {
            let (harness, script) = editor("select a", Self.tables, autoOpen: { _ in .immediately })
            harness.typeAtCaret(typed)
            #expect(script.requests.isEmpty, "\(typed)")
            #expect(harness.panel == nil, "\(typed)")
        }
    }

    // MARK: ⌃Space

    @Test func controlSpaceAsksAndAsksWiderWhileTheListIsOpen() {
        let (harness, script) = editor("select ")
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [1])
        #expect(harness.listedLabels?.count == 3)
        harness.press(#selector(NSResponder.moveDown(_:)))
        #expect(harness.selectedLabel == "order_items")
        script.items = [completionItem("a_wider_name")] + Self.tables
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [1, 2])
        #expect(harness.listedLabels?.first == "a_wider_name")
        #expect(harness.selectedLabel == "order_items", "the selection is kept")
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [1, 2, 2])
    }

    @Test func controlSpaceOnAnUnmovedListKeepsItsSelectionToo() {
        let (harness, script) = editor("select ")
        harness.coordinator.forceCompletion()
        script.items = [completionItem("a_wider_name")] + Self.tables
        harness.coordinator.forceCompletion()
        #expect(harness.listedLabels?.first == "a_wider_name")
        #expect(harness.selectedLabel == "customers")
    }

    @Test func controlSpaceOnATypedListIsTheFirstAsk() {
        let (harness, script) = editor("select ")
        harness.typeAtCaret("o")
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [0, 1])
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [0, 1, 2])
        harness.textView.insertText(";", replacementRange: harness.textView.selectedRange())
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [0, 1, 2, 1], "another position starts over")
    }

    @Test func aDotIsTheFirstAskOfItsName() {
        let (harness, script) = editor("select shop")
        harness.typeAtCaret(".")
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [1, 2])
    }

    @Test func theListStaysWhileTheWiderAnswerIsOnItsWay() {
        let (harness, script) = editor("select ")
        harness.coordinator.forceCompletion()
        script.isHeld = true
        harness.coordinator.forceCompletion()
        #expect(harness.listedLabels?.count == 3)
        harness.typeAtCaret("c")
        #expect(harness.listedLabels == ["customers"])
        script.items = [completionItem("crm.customers"), completionItem("customers")]
        script.answer(1)
        #expect(harness.listedLabels == ["customers", "crm.customers"])
    }

    @Test func controlSpaceAtASoftPositionSelectsTheFirstRow() {
        let (harness, script) = editor("select * from orders")
        harness.typeAtCaret(" ")
        #expect(harness.panel != nil && harness.selectedLabel == nil)
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [0, 1])
        #expect(harness.selectedLabel == "customers")
    }

    // MARK: Softly

    @Test func returnOnASoftListBreaksTheLine() {
        let (harness, _) = editor("select * from orders")
        harness.typeAtCaret(" ")
        #expect(harness.panel != nil)
        harness.press(insertNewline())
        #expect(harness.textView.string == "select * from orders \n")
        #expect(harness.panel == nil)
    }

    @Test func tabTakesTheFirstItemOfASoftList() {
        let (harness, _) = editor("select * from orders", Self.keywords)
        harness.typeAtCaret(" ")
        harness.press(#selector(NSResponder.insertTab(_:)))
        #expect(harness.textView.string == "select * from orders SELECT ")
    }

    @Test func theArrowsEnterASoftList() {
        let (harness, _) = editor("select * from orders")
        harness.typeAtCaret(" ")
        harness.press(#selector(NSResponder.moveDown(_:)))
        #expect(harness.selectedLabel == "customers")
        #expect(harness.caret == 21, "the caret stays")
        harness.press(#selector(NSResponder.moveDown(_:)))
        harness.press(#selector(NSResponder.moveDown(_:)))
        harness.press(insertNewline())
        #expect(harness.textView.string == "select * from orders orders")
        harness.typeAtCaret(" ")
        harness.press(#selector(NSResponder.moveUp(_:)))
        #expect(harness.selectedLabel == "orders")
    }

    @Test func escapeClosesASoftListAndALetterStartsAnOrdinaryOne() {
        let (harness, _) = editor("select * from orders")
        harness.typeAtCaret(" ")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        #expect(harness.panel == nil)
        harness.typeAtCaret("c")
        #expect(harness.selectedLabel == "customers")
    }

    @Test func typingALetterMakesASoftListAnOrdinaryOne() {
        let (harness, script) = editor("select * from orders")
        harness.typeAtCaret(" ")
        harness.typeAtCaret("o")
        #expect(script.requests.count == 1)
        #expect(harness.selectedLabel == "orders")
        harness.press(insertNewline())
        #expect(harness.textView.string == "select * from orders orders")
    }

    @Test func deletingTheLetterMakesItSoftAgain() {
        let (harness, _) = editor("select * from orders")
        harness.typeAtCaret(" o")
        #expect(harness.selectedLabel == "orders")
        harness.textView.deleteBackward(nil)
        #expect(harness.panel != nil)
        #expect(harness.selectedLabel == nil)
    }

    @Test func returnAndTabTakeTheFirstRowOfAnOrdinaryList() {
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:))] {
            let (harness, _) = editor("select * from")
            harness.typeAtCaret(" ")
            #expect(harness.selectedLabel == "customers")
            harness.press(selector)
            #expect(harness.textView.string == "select * from customers")
        }
    }

    // MARK: Accepting

    @Test func returnOnANameTypedInFullBreaksTheLine() {
        let (harness, _) = editor("select * from ")
        harness.typeAtCaret("customers")
        #expect(harness.panel == nil, "only the exact name is left")
        let (other, _) = editor("select * from ", [completionItem("orders"), completionItem("orders_old")])
        other.typeAtCaret("orders")
        #expect(other.listedLabels == ["orders", "orders_old"])
        other.press(insertNewline())
        #expect(other.textView.string == "select * from orders\n")
        #expect(other.panel == nil)
    }

    @Test func tabOnANameTypedInFullJustCloses() {
        let (harness, _) = editor("select * from ", [completionItem("orders"), completionItem("orders_old")])
        harness.typeAtCaret("orders")
        harness.press(#selector(NSResponder.insertTab(_:)))
        #expect(harness.textView.string == "select * from orders")
        #expect(harness.panel == nil)
    }

    @Test func returnOnAKeywordTypedInFullStillAddsItsSpace() {
        let (harness, _) = editor("", [completionItem("SELECT", .keyword, trailingSpace: true), completionItem("SELECTED")])
        harness.typeAtCaret("SELECT")
        harness.press(insertNewline())
        #expect(harness.textView.string == "SELECT ")
    }

    @Test func aFunctionTypedInFullIsStillOffered() {
        let (harness, _) = editor("select ", [completionItem("COUNT", .function, insert: "COUNT()", caretOffset: 6)])
        harness.typeAtCaret("count")
        #expect(harness.listedLabels == ["COUNT"])
        harness.press(insertNewline())
        #expect(harness.textView.string == "select COUNT()")
        #expect(harness.caret == 13)
    }

    @Test func acceptingIsOneUndoStep() throws {
        let (harness, _) = editor("", [completionItem("FROM", .keyword, trailingSpace: true)])
        let undo = try #require(harness.textView.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        harness.typeAtCaret("fr")
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        harness.press(insertNewline())
        undo.endUndoGrouping()
        #expect(harness.textView.string == "FROM ")
        undo.beginUndoGrouping()
        harness.typeAtCaret("t")
        undo.endUndoGrouping()
        undo.undo()
        #expect(harness.textView.string == "FROM ", "typing after it is another step")
        undo.undo()
        #expect(harness.textView.string == "fr", "the text, its space and nothing else")
        undo.undo()
        #expect(harness.textView.string == "")
        #expect(harness.panel == nil)
    }

    /// Runs the run loop until the undo manager has closed the group of the event.
    private func endEvent(_ undo: UndoManager) {
        let deadline = Date().addingTimeInterval(60)
        repeat {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        } while undo.groupingLevel > 0 && Date() < deadline
    }

    // Undone, AppKit selects the text it puts back: the next key erased the name.
    @Test func undoAndRedoOfAnAcceptanceRestoreTextAndCaret() throws {
        let count = completionItem("COUNT", .function, insert: "COUNT()", caretOffset: 6)
        // Before, the item, typed at the caret, after, its caret, and the text after undoing it and typing `n`.
        let cases: [(String, CompletionItem, String, String, Int, String)] = [
            ("select ", completionItem("counter"), "cou", "select counter", 14, "select coun"),
            ("select * from ", completionItem("orders", insert: "`orders`"), "`or", "select * from `orders`", 22, "select * from `orn`"),
            ("select ", count, "cou", "select COUNT()", 13, "select coun"),
            ("select * ", completionItem("FROM", .keyword, trailingSpace: true), "fr", "select * FROM ", 14, "select * frn"),
        ]
        for (text, item, typed, accepted, caret, retyped) in cases {
            let (harness, _) = editor(text, [item, completionItem("zzz")])
            let undo = try #require(harness.textView.undoManager)
            #expect(undo.groupsByEvent)
            for character in typed {
                harness.typeAtCaret(String(character))
                endEvent(undo)
            }
            let (before, caretBefore) = (harness.textView.string, harness.caret)
            harness.press(insertNewline())
            endEvent(undo)
            #expect(harness.textView.string == accepted)
            #expect(harness.caret == caret)
            for round in 1...2 {
                undo.undo()
                endEvent(undo)
                #expect(harness.textView.string == before, "undo \(round)")
                #expect(harness.textView.selectedRange() == NSRange(location: caretBefore, length: 0), "undo \(round) of \(accepted)")
                undo.redo()
                endEvent(undo)
                #expect(harness.textView.string == accepted, "redo \(round)")
                #expect(harness.textView.selectedRange() == NSRange(location: caret, length: 0), "redo \(round) of \(accepted)")
            }
            undo.undo()
            endEvent(undo)
            harness.typeAtCaret("n")
            #expect(harness.textView.string == retyped)
            endEvent(undo)
            undo.undo()
            endEvent(undo)
            #expect(harness.textView.string == before, "the key typed since is a step of its own")
        }
    }

    @Test func undoingAFormatSelectsWhatWasSelected() throws {
        let harness = EditorHarness("select a, b from t")
        let undo = try #require(harness.textView.undoManager)
        harness.placeCaret(9)
        endEvent(undo)
        #expect(harness.textView.replace(NSRange(location: 0, length: 18), of: "select a, b from t", with: "SELECT\n  a,\n  b\nFROM t",
                                         actionName: "Format SQL", selecting: NSRange(location: 4, length: 0)) == .replaced)
        endEvent(undo)
        undo.undo()
        endEvent(undo)
        #expect(harness.textView.string == "select a, b from t")
        #expect(harness.textView.selectedRange() == NSRange(location: 9, length: 0), "the next key must not erase the statement")
        #expect(undo.redoActionName == "Format SQL")
        undo.redo()
        endEvent(undo)
        #expect(harness.textView.selectedRange() == NSRange(location: 4, length: 0))
        #expect(undo.undoActionName == "Format SQL")
    }

    @Test func acceptingReportsOneEdit() {
        let (harness, _) = editor("select * from ")
        harness.typeAtCaret("ord")
        harness.reportedEdits = []
        harness.press(insertNewline())
        #expect(harness.reportedEdits.map(\.range) == [14..<17])
        #expect(harness.reportedEdits.map(\.replacementLength) == [6])
        #expect(harness.text == "select * from orders")
        #expect(harness.selection == NSRange(location: 20, length: 0))
    }

    @Test func anItemThatContinuesAsksAgainAtItsEnd() {
        let (harness, script) = editor("select * ", [completionItem("from", .keyword, continues: true, trailingSpace: true)])
        harness.typeAtCaret("fr")
        script.items = Self.tables
        harness.press(insertNewline())
        #expect(harness.textView.string == "select * from ")
        #expect(script.requests.map(\.cursor) == [10, 14])
        #expect(script.invocations == [0, 0])
        #expect(harness.listedLabels?.count == 3)
        #expect(harness.selectedLabel == "customers")
    }

    @Test func continuingOpensPerTheAnswer() {
        for (autoOpen, opens) in [(CompletionAutoOpen.whenTyping, false), (.softly, true)] {
            let (harness, _) = editor("select * ", [completionItem("where", .keyword, continues: true, trailingSpace: true)], autoOpen: { _ in autoOpen })
            harness.typeAtCaret("wh")
            harness.press(insertNewline())
            #expect((harness.panel != nil) == opens)
            #expect(harness.selectedLabel == nil)
        }
    }

    @Test func continuingAfterADotOpensAtOnce() throws {
        let (harness, script) = editor("select * from ", [completionItem("shop", .database, insert: "shop.", continues: true)], autoOpen: { _ in .whenTyping })
        harness.typeAtCaret("sh")
        let panel = try #require(harness.panel)
        nonisolated(unsafe) var changes: [Bool] = []
        let observation = panel.observe(\.isVisible, options: [.new]) { _, change in changes.append(change.newValue ?? false) }
        defer { observation.invalidate() }
        script.items = Self.tables
        harness.press(insertNewline())
        #expect(harness.textView.string == "select * from shop.")
        #expect(script.invocations == [0, 1])
        #expect(harness.listedLabels?.count == 3)
        #expect(changes.allSatisfy { $0 }, "no flicker: \(changes)")
    }

    @Test func acceptingAnItemThatDoesNotContinueAsksNothing() {
        let (harness, script) = editor("select * from ")
        harness.typeAtCaret("ord")
        harness.press(insertNewline())
        #expect(script.requests.count == 1)
        #expect(harness.panel == nil)
    }

    @Test func anAcceptedItemIsReportedOnceBeforeTheNextRequest() {
        var acceptedWhenAsked: [Int] = []
        let (harness, script) = editor("select * ", [completionItem("FROM", .keyword, continues: true, trailingSpace: true)],
                                       autoOpen: { _ in .whenTyping })
        script.onRequest = { [unowned harness] in acceptedWhenAsked.append(harness.acceptedCompletions.count) }
        harness.typeAtCaret("fr")
        harness.press(insertNewline())
        #expect(harness.acceptedCompletions.map(\.label) == ["FROM"])
        #expect(acceptedWhenAsked == [0, 1])
    }

    @Test func whatIsNotInsertedIsNotReportedAsAccepted() {
        let (harness, _) = editor("select * from ", [completionItem("orders"), completionItem("orders_old")])
        harness.typeAtCaret("ord")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        harness.typeAtCaret(" orders")
        harness.press(insertNewline()) // typed in full: the key breaks the line
        #expect(harness.acceptedCompletions.isEmpty)
    }

    @Test func movingOverAnExistingSpaceIsNotAnEdit() {
        let (harness, _) = editor("select * from x", [completionItem("from", .keyword, trailingSpace: true), completionItem("fromage")], autoOpen: { _ in .whenTyping })
        harness.placeCaret(13)
        harness.coordinator.forceCompletion()
        harness.reportedEdits = []
        harness.press(insertNewline())
        #expect(harness.textView.string == "select * from x")
        #expect(harness.caret == 14)
        #expect(harness.reportedEdits.isEmpty)
    }

    // MARK: Keys

    @Test func theArrowsWrapAroundAndPagesStop() {
        let (harness, _) = editor("select * from")
        harness.typeAtCaret(" ")
        harness.press(#selector(NSResponder.moveUp(_:)))
        #expect(harness.selectedLabel == "orders")
        harness.press(#selector(NSResponder.moveDown(_:)))
        #expect(harness.selectedLabel == "customers")
        harness.press(#selector(NSResponder.pageDown(_:)))
        #expect(harness.selectedLabel == "orders")
        harness.press(#selector(NSResponder.scrollPageUp(_:)))
        #expect(harness.selectedLabel == "customers")
        #expect(harness.caret == 14)
    }

    @Test func movesOfTheCaretCloseTheListAndHappen() {
        let cases: [(Selector, Int)] = [(#selector(NSResponder.moveLeft(_:)), 13), (#selector(NSResponder.moveToBeginningOfLine(_:)), 0),
                                        (#selector(NSResponder.moveToLeftEndOfLine(_:)), 0), (#selector(NSResponder.moveToEndOfLine(_:)), 14),
                                        (#selector(NSResponder.moveToEndOfParagraph(_:)), 14), (#selector(NSResponder.moveToBeginningOfDocument(_:)), 0),
                                        (#selector(NSResponder.moveWordLeft(_:)), 9), (#selector(NSResponder.moveRight(_:)), 14),
                                        (#selector(NSResponder.scrollToEndOfDocument(_:)), 14)]
        for (selector, caret) in cases {
            let (harness, _) = editor("select * from")
            harness.typeAtCaret(" ")
            #expect(harness.panel != nil)
            harness.press(selector)
            #expect(harness.panel == nil, "\(selector)")
            #expect(harness.caret == caret, "\(selector)")
        }
    }

    @Test func extendingTheSelectionClosesTheList() {
        let (harness, _) = editor("select * from")
        harness.typeAtCaret(" ")
        harness.press(#selector(NSResponder.moveUpAndModifySelection(_:)))
        #expect(harness.panel == nil)
        #expect(harness.textView.selectedRange().length > 0)
    }

    @Test func otherLineBreaksCloseTheListAndHappen() {
        for selector in [#selector(NSResponder.insertLineBreak(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))] {
            let (harness, _) = editor("select * from")
            harness.typeAtCaret(" ")
            harness.press(selector)
            #expect(harness.panel == nil)
            #expect((harness.textView.string as NSString).length == 15, "\(selector)")
        }
    }

    @Test func punctuationThatEndsTheNameClosesTheList() {
        for typed in [")", ",", "=", "+", ";", "'", "/"] {
            let (harness, _) = editor("select ", autoOpen: { _ in .whenTyping })
            harness.typeAtCaret("o")
            #expect(harness.panel != nil)
            harness.typeAtCaret(typed)
            #expect(harness.panel == nil, "\(typed)")
        }
    }

    @Test func escapeKeepsTheListClosedUntilTheNameEnds() {
        let (harness, script) = editor("select ")
        harness.typeAtCaret("or")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        #expect(harness.panel == nil)
        harness.typeAtCaret("der")
        harness.textView.deleteBackward(nil)
        #expect(harness.panel == nil)
        #expect(script.requests.count == 1, "and nothing is asked")
        harness.coordinator.forceCompletion()
        #expect(harness.panel != nil, "⌃Space opens it")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        harness.typeAtCaret(" o")
        #expect(harness.panel != nil, "the next name is another one")
    }

    @Test func escapeInABackQuotedNameKeepsItClosedPastSpaces() {
        let (harness, _) = editor("select ", [completionItem("order items")])
        harness.typeAtCaret("`or")
        #expect(harness.panel != nil)
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        harness.typeAtCaret("der i")
        #expect(harness.panel == nil)
    }

    @Test func aDismissedNameDeletedAndTypedAnewOpensTheList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        harness.textView.deleteBackward(nil)
        harness.typeAtCaret("c")
        #expect(harness.panel != nil)
    }

    @Test func anEditBeforeADismissedNameDoesNotReopenIt() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("or")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        harness.placeCaret(9)
        // Reported while the caret is in the name, as find & replace in another place does.
        harness.textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "-- c\n")
        harness.coordinator.reportPendingEdits()
        harness.placeCaretAtEnd()
        harness.typeAtCaret("d")
        #expect(harness.panel == nil)
    }

    @Test func escapeDropsAnAnswerOnItsWay() {
        let (harness, script) = editor("select ")
        script.isHeld = true
        harness.typeAtCaret("o")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        script.answer(0)
        #expect(harness.panel == nil)
    }

    @Test func wordDeletionFollowsTheName() {
        let (harness, script) = editor("select ")
        harness.typeAtCaret("orde")
        harness.press(#selector(NSResponder.deleteWordBackward(_:)))
        #expect(harness.textView.string == "select ")
        #expect(harness.panel == nil, "nothing is typed any more")
        harness.typeAtCaret("c")
        #expect(harness.listedLabels == ["customers"])
        #expect(script.requests.count == 1)
    }

    @Test func aCommandShortcutClosesTheList() throws {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        #expect(harness.panel != nil)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                                  characters: "\u{F7FF}", charactersIgnoringModifiers: "\u{F7FF}", isARepeat: false, keyCode: 0x7F))
        NSApplication.shared.sendEvent(event)
        #expect(harness.panel == nil)
    }

    @Test func controlSpaceWorksWithCapsLockOn() throws {
        let (harness, script) = editor("select ")
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .capsLock], timestamp: 0, windowNumber: 0,
                                                  context: nil, characters: "\0", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        harness.textView.keyDown(with: event)
        #expect(script.invocations == [1])
    }

    // MARK: Asking

    @Test func theEngineIsAskedOnlyWhenTheNameChanges() {
        let (harness, script) = editor("select * from")
        harness.typeAtCaret(" ord")
        for _ in 0..<3 { harness.textView.deleteBackward(nil) }
        harness.typeAtCaret("zzz")
        #expect(harness.panel == nil, "nothing matches")
        for _ in 0..<3 { harness.textView.deleteBackward(nil) }
        #expect(harness.listedLabels?.count == 3)
        #expect(script.requests.count == 1)
        harness.typeAtCaret("c,o")
        #expect(script.requests.count == 2)
    }

    @Test func offOnlyControlSpaceOpensLists() throws {
        let (harness, script) = editor("select * from", [completionItem("shop", .database, insert: "shop.", continues: true)])
        try #require(harness.completion).suggestsWhileTyping = { false }
        harness.typeAtCaret(" s.`(,x")
        harness.textView.insertText("订单", replacementRange: harness.textView.selectedRange())
        #expect(script.requests.isEmpty)
        harness.typeAtCaret(" ")
        harness.coordinator.forceCompletion()
        #expect(script.invocations == [1])
        #expect(harness.panel != nil)
        harness.typeAtCaret("sh")
        #expect(harness.listedLabels == ["shop"], "an open list follows the typing")
        harness.press(insertNewline())
        #expect(harness.textView.string.contains(" shop."))
        #expect(script.requests.count == 1, "and nothing opens after it")
        #expect(harness.panel == nil)
    }

    // MARK: Adversarial

    @Test func anAnswerToAnOlderRequestIsDropped() {
        let (harness, script) = editor("select ")
        script.isHeld = true
        harness.typeAtCaret("o")
        harness.typeAtCaret(" c")
        #expect(script.requests.count == 2, "the space's answer is for the name after it too")
        script.answer(0)
        #expect(harness.panel == nil)
        script.answer(1)
        #expect(harness.listedLabels == ["customers"])
    }

    @Test func anAnswerAfterTheWindowClosedIsDropped() {
        let (harness, script) = editor("select ")
        script.isHeld = true
        harness.typeAtCaret("o")
        harness.window.close()
        script.answer(0)
        #expect(harness.panel == nil)
        #expect(harness.coordinator.visibleCompletions == nil)
    }

    @Test func anAnswerAfterTheEditorLeftItsWindowIsDropped() {
        let (harness, script) = editor("select ")
        script.isHeld = true
        harness.typeAtCaret("o")
        harness.window.contentView = NSView()
        script.answer(0)
        #expect(harness.coordinator.visibleCompletions == nil)
    }

    @Test func leavingTheWindowClosesTheList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        #expect(harness.panel != nil)
        harness.window.contentView = NSView()
        #expect(harness.coordinator.visibleCompletions == nil)
        #expect(harness.window.childWindows?.isEmpty ?? true)
    }

    @Test func hidingTheEditorClosesTheList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        harness.textView.isHidden = true
        #expect(harness.panel == nil)
    }

    @Test func theTaskOfAnEndedCompletionIsCancelled() throws {
        let (harness, script) = editor("select ")
        var tasks: [Task<Void, Never>] = []
        script.makeTask = {
            let task = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(60)) }
            tasks.append(task)
            return task
        }
        harness.typeAtCaret("o")
        #expect(tasks.map(\.isCancelled) == [false], "the rest of the answer is still wanted")
        harness.typeAtCaret(";")
        #expect(tasks.map(\.isCancelled) == [true])
        harness.typeAtCaret(" ")
        harness.typeAtCaret(".")
        #expect(tasks.map(\.isCancelled) == [true, true, false])
        harness.coordinator.hideCompletions()
        #expect(tasks.map(\.isCancelled) == [true, true, true])
    }

    // Answering inside the request may already end it: what it still loads is not wanted.
    @Test func theTaskOfARequestWhoseAnswerDoesNotFitIsCancelled() {
        var task: Task<Void, Never>?
        let harness = EditorHarness("select ", completionProvider: { request, deliver in
            deliver(CompletionResult(replacementRange: 500..<510, prefix: "", items: Self.tables))
            let rest = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(60)) }
            task = rest
            return rest
        })
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        #expect(task?.isCancelled == true)
        #expect(harness.panel == nil)
    }

    @Test func undoAndRedoCloseTheList() throws {
        let (harness, _) = editor("select ")
        let undo = try #require(harness.textView.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        harness.typeAtCaret("or")
        undo.endUndoGrouping()
        #expect(harness.panel != nil)
        undo.undo()
        #expect(harness.panel == nil)
        undo.redo()
        #expect(harness.textView.string == "select or")
        #expect(harness.panel == nil, "redo is not typing")
    }

    @Test func formattingClosesTheList() {
        let (harness, _) = editor("select a, ")
        harness.typeAtCaret("o")
        #expect(harness.panel != nil)
        let outcome = harness.textView.replace(NSRange(location: 0, length: 6), of: "select a, o", with: "SELECT", actionName: "Format SQL",
                                               selecting: NSRange(location: 11, length: 0))
        #expect(outcome == .replaced)
        #expect(harness.panel == nil)
    }

    @Test func anEditOfTheStorageClosesTheList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        harness.textView.textStorage?.replaceCharacters(in: NSRange(location: 8, length: 0), with: "rders")
        #expect(harness.panel == nil, "the list describes other text")
        harness.press(insertNewline())
        #expect(harness.textView.string == "select orders\n" || harness.textView.string == "select o\nrders")
    }

    @Test func theBindingReplacingTheTextClosesTheList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        harness.text = "delete from t"
        harness.render()
        #expect(harness.textView.string == "delete from t")
        #expect(harness.panel == nil)
    }

    @Test func aReadOnlyEditorCompletesNothing() {
        let (harness, script) = editor("select ")
        harness.isEditable = false
        harness.render()
        harness.coordinator.forceCompletion()
        #expect(script.requests.isEmpty)
        // Made read-only while a list is open: nothing is accepted.
        let (other, _) = editor("select ")
        other.typeAtCaret("o")
        other.isEditable = false
        other.render()
        other.press(insertNewline())
        #expect(other.textView.string == "select o")
        #expect(other.panel == nil)
    }

    @Test func movingTheCaretElsewhereClosesTheList() {
        let (harness, _) = editor("select ")
        harness.typeAtCaret("o")
        harness.placeCaret(0)
        #expect(harness.panel == nil)
    }

    @Test func aSelectionOpensNothing() {
        let (harness, script) = editor("select orders")
        harness.textView.setSelectedRange(NSRange(location: 7, length: 6))
        harness.coordinator.forceCompletion()
        #expect(script.requests.isEmpty)
        harness.typeAtCaret("o")
        #expect(harness.listedLabels == ["orders", "order_items"], "typing over it starts a name")
    }

    @Test func twoEditorsHaveTheirOwnLists() {
        let (first, _) = editor("select ")
        let (second, _) = editor("select ")
        first.typeAtCaret("o")
        second.typeAtCaret("c")
        #expect(first.listedLabels == ["orders", "order_items"])
        #expect(second.listedLabels == ["customers"])
        first.press(insertNewline())
        #expect(first.textView.string == "select orders")
        #expect(second.textView.string == "select c")
        #expect(second.panel != nil)
    }

    @Test func nothingIsKeptAliveByAnOpenList() async throws {
        weak var textView: SQLTextView?
        weak var coordinator: SQLEditor.Coordinator?
        weak var completion: SQLCompletionController?
        weak var panel: CompletionPanel?
        autoreleasepool {
            let (harness, script) = editor("select ")
            script.isHeld = true
            harness.typeAtCaret("o")
            script.answer(0)
            textView = harness.textView
            coordinator = harness.coordinator
            completion = harness.completion
            panel = harness.panel
            #expect(panel != nil)
            // The harness's own cycle: the bindings of the view it plays.
            harness.coordinator.parent = SQLEditor(text: .constant(""), selection: .constant(NSRange(location: 0, length: 0)))
            harness.textView.undoManager?.removeAllActions()
            harness.window.close()
        }
        _ = try await eventually { textView == nil && coordinator == nil && completion == nil && panel == nil }
        #expect(coordinator == nil)
        #expect(completion == nil)
        #expect(panel == nil)
        #expect(textView == nil)
    }

    // A controller released with its list open (its editor is gone) takes the panel along.
    @Test func aReleasedControllerTakesItsPanelAlong() async throws {
        let host = CompletionHostStub()
        var controller: SQLCompletionController? = SQLCompletionController(host: host)
        controller?.openExplicitly()
        let panel = try #require(host.window.childWindows?.first as? CompletionPanel)
        #expect(panel.isVisible)
        controller = nil
        #expect(try await eventually { !panel.isVisible })
        #expect(host.window.childWindows?.isEmpty ?? true)
    }
}

/// An editor without a coordinator.
@MainActor
private final class CompletionHostStub: SQLCompletionHost {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    let textView = SQLTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    let script = ScriptedProvider([completionItem("orders")])

    init() {
        window.isReleasedWhenClosed = false
        textView.string = "select "
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        window.contentView = textView
    }

    var completionTextView: SQLTextView? { textView }
    var completionProvider: CompletionProvider? { script.provider }
    var acceptsCompletion: Bool { true }
    func completionAccepted(_ item: CompletionItem) {}
    var hasPendingEdits: Bool { false }
    func completionStatementRange(at cursor: Int) -> Range<Int>? { nil }
}

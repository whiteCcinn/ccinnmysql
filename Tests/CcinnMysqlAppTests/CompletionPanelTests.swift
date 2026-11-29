import AppKit
@testable import CcinnMysqlKit
import SwiftUI
import Testing
@testable import CcinnMysql

/// The list's window: what its rows show and say, its size, clicks, and what closes it.
extension CompletionPopupTests {
    private func panel(_ items: [CompletionItem], selecting initial: CompletionList.InitialSelection = .first) -> CompletionPanel {
        _ = NSApplication.shared
        var list = CompletionList()
        list.update(items: items, prefix: "", selecting: initial)
        let panel = CompletionPanel()
        panel.show(list)
        panel.setFrame(NSRect(origin: NSPoint(x: 200, y: 200), size: panel.fittingContentSize), display: true)
        return panel
    }

    private func table(_ panel: CompletionPanel) throws -> NSTableView {
        func find(_ view: NSView) -> NSTableView? { view as? NSTableView ?? view.subviews.lazy.compactMap(find).first }
        return try #require(panel.contentView.flatMap(find))
    }

    /// The visible texts of the panel's labels (the footer).
    private func labels(_ panel: CompletionPanel) -> [String] {
        func find(_ view: NSView) -> [String] {
            if view.isHidden { return [] }
            if let field = view as? NSTextField { return [field.stringValue] }
            return view.subviews.flatMap(find)
        }
        return panel.contentView.map(find) ?? []
    }

    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func pixels(_ view: NSView) throws -> Data {
        let bitmap = try bitmap(view)
        let bytes = try #require(bitmap.bitmapData)
        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }

    private func row(_ index: Int, of panel: CompletionPanel) throws -> NSView {
        panel.contentView?.layoutSubtreeIfNeeded()
        return try #require(table(panel).view(atColumn: 0, row: index, makeIfNecessary: true))
    }

    // MARK: Rows

    @Test func matchedLettersLookDifferent() throws {
        let plain = panel([completionItem("customer_id", .column)], selecting: .none)
        let matched = panel([completionItem("customer_id", .column, matching: [0..<4, 9..<11])], selecting: .none)
        #expect(try pixels(row(0, of: plain)) != pixels(row(0, of: matched)))
    }

    @Test func matchedRangesOutsideTheLabelAreIgnored() throws {
        let odd = panel([completionItem("id", matching: [0..<1, 1..<400, 300..<400, -5 ..< -2, 2..<2])], selecting: .none)
        _ = try pixels(row(0, of: odd))
    }

    @Test func rowsDrawInLightAndDark() throws {
        let items = [completionItem("orders", .table, detail: "table"), completionItem("SELECT", .keyword)]
        var rendered: [Data] = []
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let panel = panel(items, selecting: .none)
            panel.appearance = NSAppearance(named: name)
            rendered.append(try pixels(row(0, of: panel)))
        }
        #expect(rendered.first != rendered.last)
    }

    @Test func aSelectedRowLooksDifferent() throws {
        let items = [completionItem("orders"), completionItem("customers")]
        let first = panel(items)
        let none = panel(items, selecting: .none)
        #expect(first.selectedRow == 0)
        #expect(none.selectedRow == nil)
        #expect(try pixels(table(first)) != pixels(table(none)))
    }

    @Test func everyKindHasItsIcon() throws {
        for kind in CompletionKindStyle.allKinds {
            let style = CompletionKindStyle(kind)
            #expect(NSImage(systemSymbolName: style.symbolName, accessibilityDescription: nil) != nil, "\(style.symbolName)")
            #expect(!style.name.isEmpty)
        }
    }

    // Rows on screen are rewritten in place; those scrolled out of view must not come back with the items they had.
    @Test func rowsScrolledOutOfViewFollowTheList() throws {
        let panel = panel((0..<60).map { completionItem("old\($0)") })
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        panel.select(59)
        panel.displayIfNeeded()
        var list = CompletionList()
        list.update(items: (0..<40).map { completionItem("new\($0)") }, prefix: "n", selecting: .none)
        panel.show(list)
        for index in [0, 5, 20, 39] {
            panel.select(index)
            panel.displayIfNeeded()
            #expect(try row(index, of: panel).accessibilityLabel() == "new\(index), table")
        }
        #expect(try table(panel).numberOfRows == 40)
        list.update(items: (0..<100).map { completionItem("third\($0)") }, prefix: "t", selecting: .first)
        panel.show(list)
        for index in 0..<100 {
            #expect(try row(index, of: panel).accessibilityLabel() == "third\(index), table")
        }
    }

    @Test func aPreparedPanelShowsNothingOfItsPreparation() throws {
        let prepared = CompletionPanel()
        prepared.prepare()
        #expect(!prepared.isVisible)
        #expect(try table(prepared).numberOfRows == 0)
        var list = CompletionList()
        list.update(items: [completionItem("orders")], prefix: "", selecting: .first)
        prepared.show(list, startingOver: true)
        #expect(labels(prepared).isEmpty, "no footer")
        #expect(prepared.fittingContentSize == panel([completionItem("orders")]).fittingContentSize)
    }

    @Test func rowsSayWhatTheyAre() throws {
        let panel = panel([completionItem("customer_id", .column, detail: "int · orders", documentation: "Who ordered"),
                           completionItem("COUNT", .function, detail: "COUNT(expr)")])
        let first = try row(0, of: panel)
        #expect(first.isAccessibilityElement())
        #expect(first.accessibilityLabel() == "customer_id, column, int · orders")
        #expect(try row(1, of: panel).accessibilityLabel() == "COUNT, function, COUNT(expr)")
        #expect(try table(panel).accessibilityLabel()?.isEmpty == false)
    }

    // MARK: Footer

    @Test func theFooterDescribesTheSelectedItem() {
        let panel = panel([completionItem("COUNT", .function, detail: "COUNT(expr)"),
                           completionItem("city", .column, detail: "varchar", documentation: "Where they live\nand work"),
                           completionItem("orders", .table)])
        #expect(labels(panel) == ["COUNT(expr)"])
        panel.select(1)
        #expect(labels(panel) == ["Where they live and work"])
        panel.select(2)
        #expect(labels(panel) == [""], "kept, empty: the list does not jump")
        panel.select(nil)
        #expect(labels(panel) == [""])
    }

    @Test func aListWithoutAnythingToSayHasNoFooter() {
        let plain = panel([completionItem("orders", detail: "table")])
        #expect(labels(plain).isEmpty)
        let described = panel([completionItem("orders", documentation: "Every order")])
        #expect(described.fittingContentSize.height > plain.fittingContentSize.height)
    }

    @Test func aHugeCommentIsCut() {
        let panel = panel([completionItem("orders", documentation: String(repeating: "x", count: 100_000))])
        #expect(labels(panel).allSatisfy { $0.count <= 400 })
    }

    // MARK: Size

    @Test func theWidthFollowsTheContentBetweenItsLimits() {
        #expect(panel([completionItem("id")]).fittingContentSize.width == CompletionPanel.minimumWidth)
        #expect(panel([completionItem(String(repeating: "w", count: 300))]).fittingContentSize.width == CompletionPanel.maximumWidth)
        let middle = panel([completionItem(String(repeating: "w", count: 40), detail: "varchar(255) · orders")]).fittingContentSize.width
        #expect(middle > CompletionPanel.minimumWidth && middle < CompletionPanel.maximumWidth)
    }

    @Test func theHeightFollowsTheRowsUpToNine() {
        let items = (0..<20).map { completionItem("t\($0)") }
        let nine = panel(Array(items.prefix(9))).fittingContentSize.height
        #expect(panel(items).fittingContentSize.height == nine)
        #expect(panel(Array(items.prefix(1))).fittingContentSize.height == nine - 8 * CompletionPanel.rowHeight)
    }

    @Test func theSelectedRowIsScrolledIntoView() throws {
        let panel = panel((0..<50).map { completionItem("t\($0)") })
        panel.contentView?.layoutSubtreeIfNeeded()
        let table = try table(panel)
        panel.select(40)
        #expect(table.visibleRect.contains(table.rect(ofRow: 40)))
        panel.select(0)
        #expect(table.visibleRect.contains(table.rect(ofRow: 0)))
    }

    @Test func theFrameStaysWhileTheListNarrowsAndOnBothSides() throws {
        for flipped in [false, true] {
            let script = ScriptedProvider((0..<12).map { completionItem("o\($0)") } + [completionItem("orders")])
            let harness = EditorHarness("select ", completionProvider: script.provider)
            let screen = try #require(NSScreen.main).visibleFrame
            harness.window.setFrameOrigin(NSPoint(x: screen.midX - 400, y: flipped ? screen.minY - 350 : screen.maxY - 500))
            harness.placeCaretAtEnd()
            harness.typeAtCaret("o")
            let opened = try #require(harness.panel).frame
            let caret = harness.textView.firstRect(forCharacterRange: NSRange(location: 7, length: 0), actualRange: nil)
            #expect((opened.minY > caret.minY) == flipped, "above the line only when there is no room below")
            harness.typeAtCaret("rd")
            #expect(harness.listedLabels == ["orders"])
            #expect(harness.panel?.frame == opened)
        }
    }

    // MARK: Focus

    @Test func thePanelNeverTakesTheKeyboard() throws {
        let script = ScriptedProvider([completionItem("orders"), completionItem("order_items")])
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        let panel = try #require(harness.panel)
        panel.makeKeyAndOrderFront(nil)
        #expect(!panel.isKeyWindow && !panel.canBecomeKey && !panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(harness.window.firstResponder === harness.textView)
        #expect(panel.parent === harness.window)
        #expect(try table(panel).acceptsFirstResponder == false)
    }

    @Test func aClickAcceptsItsRow() throws {
        let script = ScriptedProvider([completionItem("orders"), completionItem("order_items")])
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        let panel = try #require(harness.panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        let table = try table(panel)
        let center = table.convert(NSPoint(x: table.bounds.midX, y: table.rect(ofRow: 1).midY), to: nil)
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let hit = try #require(panel.contentView?.hitTest(panel.contentView?.convert(center, from: nil) ?? .zero))
        #expect(hit === table)
        #expect(hit.acceptsFirstMouse(for: nil), "the panel is never key: the first click must count")
        hit.mouseDown(with: try event(.leftMouseDown, at: center))
        #expect(harness.selectedLabel == "order_items")
        hit.mouseUp(with: try event(.leftMouseUp, at: center))
        #expect(harness.textView.string == "select order_items")
        #expect(harness.window.firstResponder === harness.textView)
        #expect(harness.panel == nil)
    }

    @Test func aPressReleasedOnAnotherRowAcceptsNothing() throws {
        let script = ScriptedProvider([completionItem("orders"), completionItem("order_items")])
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        let panel = try #require(harness.panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        let table = try table(panel)
        func event(_ type: NSEvent.EventType, row: Int) throws -> NSEvent {
            let point = table.convert(NSPoint(x: 20, y: table.rect(ofRow: row).midY), to: nil)
            return try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        table.mouseDown(with: try event(.leftMouseDown, row: 0))
        table.mouseUp(with: try event(.leftMouseUp, row: 1))
        #expect(harness.textView.string == "select o")
    }

    // A second answer between press and release moved the row: what was pressed is not under the mouse any more.
    @Test func anItemThatMovedDuringThePressIsNotAccepted() throws {
        let script = ScriptedProvider([completionItem("orders"), completionItem("order_items")])
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        let panel = try #require(harness.panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        let table = try table(panel)
        let point = table.convert(NSPoint(x: 20, y: table.rect(ofRow: 0).midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        table.mouseDown(with: try event(.leftMouseDown))
        script.items = [completionItem("o"), completionItem("orders"), completionItem("order_items")]
        script.answer(0)
        #expect(harness.selectedLabel == "orders", "the pressed item stays selected")
        table.mouseUp(with: try event(.leftMouseUp))
        #expect(harness.textView.string == "select o")
    }

    // MARK: Closing

    @Test func whatHappensToTheWindowClosesTheList() throws {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification,
                                          NSWindow.didMiniaturizeNotification]
        for name in names {
            let script = ScriptedProvider([completionItem("orders")])
            let harness = EditorHarness("select ", completionProvider: script.provider)
            harness.placeCaretAtEnd()
            harness.typeAtCaret("o")
            #expect(harness.panel != nil)
            center.post(name: name, object: NSWindow())
            #expect(harness.panel != nil, "another window's \(name.rawValue)")
            center.post(name: name, object: harness.window)
            #expect(harness.panel == nil, "\(name.rawValue)")
        }
    }

    @Test func scrollingAndResizingTheEditorCloseTheList() throws {
        let script = ScriptedProvider([completionItem("orders")])
        let harness = EditorHarness(String(repeating: "\n", count: 60) + "select ", completionProvider: script.provider, scrolls: true, height: 200)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        #expect(harness.panel != nil)
        harness.textView.scroll(.zero)
        #expect(harness.panel == nil)
        harness.coordinator.forceCompletion()
        #expect(harness.panel != nil)
        harness.scrollView?.setFrameSize(NSSize(width: 500, height: 150))
        #expect(harness.panel == nil)
    }

    @Test func aPressOutsideTheListClosesIt() throws {
        let script = ScriptedProvider([completionItem("orders")])
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        #expect(harness.panel != nil)
        let press = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        NSApplication.shared.sendEvent(press)
        #expect(harness.panel == nil)
    }

    @Test func losingTheFocusClosesTheList() {
        let script = ScriptedProvider([completionItem("orders")])
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        harness.window.makeFirstResponder(nil)
        #expect(harness.panel == nil)
    }
}

// MARK: - In SwiftUI

@MainActor
@Observable
private final class HostedEditorModel {
    var text = "select "
    var selection = NSRange(location: 7, length: 0)
    var isShown = true
}

private struct HostedEditor: View {
    @Bindable var model: HostedEditorModel
    let provider: CompletionProvider

    var body: some View {
        if model.isShown {
            SQLEditor(text: $model.text, selection: $model.selection, completionProvider: provider)
        } else {
            Text("another tab")
        }
    }
}

extension CompletionPopupTests {
    /// Runs the main loop, SwiftUI's updates included: for 200 ms, or until `condition` holds (or that takes too long).
    private func settle(_ window: NSWindow, until condition: (() -> Bool)? = nil) async throws {
        for step in 0..<250 {
            window.contentView?.layoutSubtreeIfNeeded()
            if condition?() ?? (step >= 10) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func panel(of window: NSWindow) -> CompletionPanel? {
        window.childWindows?.lazy.compactMap { $0 as? CompletionPanel }.first { $0.isVisible }
    }

    @Test func theListSurvivesSwiftUIsUpdatesAndClosesWithItsTab() async throws {
        let model = HostedEditorModel()
        let script = ScriptedProvider(Self.tables)
        let window = NSWindow(contentRect: NSRect(x: -5_000, y: -5_000, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HostedEditor(model: model, provider: script.provider))
        window.orderFront(nil)
        defer { window.close() }
        func find(_ view: NSView) -> SQLTextView? { view as? SQLTextView ?? view.subviews.lazy.compactMap(find).first }
        try await settle(window) { window.contentView.flatMap(find) != nil }
        let textView = try #require(window.contentView.flatMap(find))
        window.makeFirstResponder(textView)
        for key in ["o", "r", "d"] {
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            textView.insertText(key, replacementRange: textView.selectedRange())
            #expect(panel(of: window) != nil)
            try await settle(window)
            #expect(panel(of: window) != nil, "still open once SwiftUI has caught up with \(key)")
        }
        #expect(model.text == "select ord")
        textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(model.text == "select orders")
        #expect(model.selection == NSRange(location: 13, length: 0))
        try await settle(window)
        #expect(textView.string == "select orders")
        textView.insertText(" ", replacementRange: textView.selectedRange())
        textView.insertText("c", replacementRange: textView.selectedRange())
        #expect(panel(of: window) != nil)
        model.isShown = false
        try await settle(window) { panel(of: window) == nil }
        #expect(panel(of: window) == nil)
    }
}

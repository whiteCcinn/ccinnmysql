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

    /// WCAG contrast of `text` on `ground`.
    private func contrast(_ text: NSColor, on ground: NSColor) throws -> CGFloat {
        func luminance(_ color: NSColor) throws -> CGFloat {
            let rgb = try #require(color.usingColorSpace(.sRGB))
            func linear(_ value: CGFloat) -> CGFloat { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        let lights = try [luminance(text), luminance(ground)].sorted()
        return (lights[1] + 0.05) / (lights[0] + 0.05)
    }

    @Test func theSelectedRowIsReadableInLightAndDark() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            var resolved: [NSColor] = []
            appearance.performAsCurrentDrawingAppearance {
                let colors = [CompletionColors.selectedText, CompletionColors.selectedGround, CompletionColors.selectedDetail]
                resolved = colors.compactMap { $0.usingColorSpace(.sRGB) }
            }
            try #require(resolved.count == 3)
            let (text, ground, detail) = (resolved[0], resolved[1], resolved[2])
            #expect(try contrast(text, on: ground) >= 4.5, "\(name.rawValue)")
            // The detail is translucent: what is seen is it over the row.
            let seen = try #require(ground.blended(withFraction: detail.alphaComponent, of: detail.withAlphaComponent(1)))
            #expect(try contrast(seen, on: ground) >= 4.5, "\(name.rawValue), detail")
        }
    }

    // AppKit de-emphasises the selection of a window that is not key, which the panel never is.
    @Test func theSelectedRowLooksTheSameWhenItsWindowIsNotKey() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let panel = panel([completionItem("orders", detail: "table", matching: [0..<3]), completionItem("customers")])
            panel.appearance = NSAppearance(named: name)
            panel.contentView?.layoutSubtreeIfNeeded()
            #expect(!panel.isKeyWindow)
            let rowView = try #require(table(panel).rowView(atRow: 0, makeIfNecessary: true))
            var rendered: [Data] = []
            for isEmphasized in [true, false] {
                rowView.isEmphasized = isEmphasized
                rowView.needsDisplay = true
                rendered.append(try pixels(rowView))
            }
            #expect(rendered.first == rendered.last, "\(name.rawValue)")
        }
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

    // The panel is not in its window yet when its rows are set for the first time.
    @Test func voiceOverHearsTheSelectedItemWhenTheListOpensAndWhenItMoves() throws {
        let script = ScriptedProvider([completionItem("orders", detail: "table"), completionItem("order_items")])
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        var heard: [String] = []
        let completion = try #require(harness.completion)
        completion.announce = { heard.append($0) }
        harness.typeAtCaret("o")
        #expect(heard == ["orders, table, table"])
        harness.press(#selector(NSResponder.moveDown(_:)))
        #expect(heard == ["orders, table, table", "order_items, table"])
        script.answer(0)
        #expect(heard.count == 2, "the same selection is not said again")
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        harness.coordinator.forceCompletion()
        #expect(heard.count == 3, "another list says its own")
    }

    @Test func voiceOverHearsNothingOfASoftListUntilItIsEntered() throws {
        let script = ScriptedProvider([completionItem("orders")], autoOpen: { _ in .softly })
        let harness = EditorHarness("select", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        var heard: [String] = []
        try #require(harness.completion).announce = { heard.append($0) }
        harness.typeAtCaret(" ")
        #expect(harness.panel != nil)
        #expect(heard.isEmpty)
        harness.press(#selector(NSResponder.moveDown(_:)))
        #expect(heard == ["orders, table"])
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

    @Test func theEdgeAtTheLineStaysWhileTheHeightFitsTheRowsOnBothSides() throws {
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
            let narrowed = try #require(harness.panel).frame
            #expect(narrowed.height == opened.height - 8 * CompletionPanel.rowHeight, "one row of nine")
            #expect(narrowed.width == opened.width && narrowed.minX == opened.minX)
            #expect(flipped ? narrowed.minY == opened.minY : narrowed.maxY == opened.maxY)
            for _ in 0..<2 { harness.textView.deleteBackward(nil) }
            #expect(harness.panel?.frame == opened)
            let widened = try #require(harness.panel)
            widened.contentView?.layoutSubtreeIfNeeded()
            let table = try table(widened)
            #expect(table.rows(in: table.visibleRect).length == CompletionPanel.visibleRows, "and shows nine rows again")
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

    /// The list of an editor that typed `o`, and a press or release on its first row.
    private func pressable(_ items: [CompletionItem]) throws -> (harness: EditorHarness, script: ScriptedProvider, mouse: (NSEvent.EventType) throws -> Void) {
        let script = ScriptedProvider(items)
        let harness = EditorHarness("select ", completionProvider: script.provider)
        harness.placeCaretAtEnd()
        harness.typeAtCaret("o")
        let panel = try #require(harness.panel)
        let table = try table(panel)
        let mouse: (NSEvent.EventType) throws -> Void = { type in
            panel.contentView?.layoutSubtreeIfNeeded()
            let point = table.convert(NSPoint(x: 20, y: CompletionPanel.rowHeight / 2), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { table.mouseDown(with: event) } else { table.mouseUp(with: event) }
        }
        return (harness, script, mouse)
    }

    // The item is gone and another one has its row: that is not the one that was pressed.
    @Test func anItemThatWentAwayDuringThePressAcceptsNothing() throws {
        let (harness, script, mouse) = try pressable([completionItem("orders")])
        try mouse(.leftMouseDown)
        script.items = [completionItem("owners")]
        script.answer(0)
        #expect(harness.listedLabels == ["owners"])
        try mouse(.leftMouseUp)
        #expect(harness.textView.string == "select o")
    }

    @Test func aPressEndsWhenItsListCloses() throws {
        let (harness, _, mouse) = try pressable([completionItem("orders"), completionItem("owners")])
        try mouse(.leftMouseDown)
        harness.press(#selector(NSResponder.cancelOperation(_:)))
        harness.typeAtCaret(" o")
        #expect(harness.panel != nil, "another list, the same row")
        try mouse(.leftMouseUp)
        #expect(harness.textView.string == "select o o")
        #expect(harness.panel != nil)
    }

    @Test func aPressEndsWhenTheListIsAnotherNames() throws {
        let (harness, script, mouse) = try pressable([completionItem("orders"), completionItem("owners")])
        try mouse(.leftMouseDown)
        script.autoOpen = { _ in .immediately }
        harness.typeAtCaret(" ")
        #expect(harness.listedLabels?.first == "orders", "replaced in place")
        try mouse(.leftMouseUp)
        #expect(harness.textView.string == "select o ")
    }

    @Test func aPressSurvivesTheSameAnswerAgain() throws {
        let (harness, script, mouse) = try pressable([completionItem("orders"), completionItem("owners")])
        try mouse(.leftMouseDown)
        script.answer(0)
        try mouse(.leftMouseUp)
        #expect(harness.textView.string == "select orders")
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

    @Test func controlSpaceWithTheCaretScrolledOutOfViewScrollsItBackFirst() throws {
        let script = ScriptedProvider([completionItem("orders")])
        let harness = EditorHarness(String(repeating: "\n", count: 80) + "select ", completionProvider: script.provider, scrolls: true, height: 200)
        let screen = try #require(NSScreen.main).visibleFrame
        harness.window.setFrameOrigin(NSPoint(x: screen.midX - 400, y: screen.midY))
        harness.placeCaretAtEnd()
        harness.textView.scroll(.zero)
        harness.coordinator.forceCompletion()
        let panel = try #require(harness.panel)
        // Zero for text out of view.
        let caret = harness.textView.firstRect(forCharacterRange: NSRange(location: harness.caret, length: 0), actualRange: nil)
        let visible = harness.window.convertToScreen(harness.textView.convert(harness.textView.visibleRect, to: nil))
        #expect(caret.height > 0 && visible.minY <= caret.minY && caret.maxY <= visible.maxY, "the caret is in view")
        #expect(abs(panel.frame.maxY - caret.minY) <= 4 || abs(panel.frame.minY - caret.maxY) <= 4, "and the list is at it")
    }

    @Test(arguments: ["", "select 1;\n", "\n\n"])
    func controlSpaceOpensOnAnEmptyLine(_ text: String) {
        let script = ScriptedProvider([completionItem("SELECT", .keyword)])
        for scrolls in [false, true] {
            let harness = EditorHarness(text, completionProvider: script.provider, scrolls: scrolls)
            harness.placeCaretAtEnd()
            harness.coordinator.forceCompletion()
            #expect(harness.panel != nil)
        }
    }

    // A name that starts above the visible part (it wraps): the list would be outside the editor.
    @Test func aNameThatStartsOutOfViewOpensNothing() throws {
        let script = ScriptedProvider([completionItem("o")])
        let harness = EditorHarness("select ", completionProvider: script.provider, scrolls: true, height: 60)
        harness.placeCaretAtEnd()
        harness.textView.insertText(String(repeating: "o", count: 2_000), replacementRange: harness.textView.selectedRange())
        script.items = [completionItem(String(repeating: "o", count: 2_100))]
        harness.coordinator.forceCompletion()
        #expect(script.requests.count >= 1)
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
    /// The text SwiftUI last updated the editor for.
    @ObservationIgnored private(set) var updatedText: String?

    /// Called by the view's body, which updates the editor in the same turn.
    func noteUpdate() { updatedText = text }
}

private struct HostedEditor: View {
    @Bindable var model: HostedEditorModel
    let provider: CompletionProvider

    var body: some View {
        let _ = model.noteUpdate()
        if model.isShown {
            SQLEditor(text: $model.text, selection: $model.selection, completionProvider: provider)
        } else {
            Text("another tab")
        }
    }
}

extension CompletionPopupTests {
    /// Lets SwiftUI and AppKit work until `condition` holds.
    private func settle(_ window: NSWindow, until condition: () -> Bool) async throws -> Bool {
        try await eventually {
            window.contentView?.layoutSubtreeIfNeeded()
            return condition()
        }
    }

    /// SwiftUI has updated the editor for the text it has now, and everything that started has had its turns.
    private func catchUp(_ window: NSWindow, _ model: HostedEditorModel, _ textView: SQLTextView) async throws {
        let updated = try await settle(window) { model.text == textView.string && model.updatedText == textView.string }
        #expect(updated, "SwiftUI updated the editor for \(textView.string.suffix(20))")
        for _ in 0..<3 {
            await Task.yield()
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func panel(of window: NSWindow) -> CompletionPanel? {
        window.childWindows?.lazy.compactMap { $0 as? CompletionPanel }.first { $0.isVisible }
    }

    /// An editor as the app builds it, and its text view.
    private func hosted(_ text: String, _ provider: @escaping CompletionProvider, height: CGFloat = 300) async throws
        -> (window: NSWindow, textView: SQLTextView, model: HostedEditorModel) {
        let model = HostedEditorModel()
        model.text = text
        model.selection = NSRange(location: (text as NSString).length, length: 0)
        let window = NSWindow(contentRect: NSRect(x: -5_000, y: -5_000, width: 600, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HostedEditor(model: model, provider: provider))
        window.orderFront(nil)
        func find(_ view: NSView) -> SQLTextView? { view as? SQLTextView ?? view.subviews.lazy.compactMap(find).first }
        #expect(try await settle(window) { (window.contentView.flatMap(find)?.visibleRect.height ?? 0) > 0 })
        let textView = try #require(window.contentView.flatMap(find))
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
        try await catchUp(window, model, textView)
        return (window, textView, model)
    }

    // The 100th line makes the ruler wider, which moves the clip view, but nobody resized anything.
    @Test func theRulerWideningRightAfterAKeyKeepsTheList() async throws {
        let script = ScriptedProvider(Self.tables)
        let (window, textView, model) = try await hosted(String(repeating: "-- a line\n", count: 98) + "select", script.provider)
        defer { window.close() }
        let ruler = try #require(textView.enclosingScrollView?.verticalRulerView)
        let width = ruler.ruleThickness
        textView.insertText("\n", replacementRange: textView.selectedRange())
        textView.insertText("o", replacementRange: textView.selectedRange())
        #expect(panel(of: window) != nil)
        #expect(try await settle(window) { ruler.ruleThickness > width }, "the ruler is wider")
        try await catchUp(window, model, textView)
        #expect(panel(of: window) != nil, "and the list still open")
    }

    @Test func aScrollerAppearingRightAfterAKeyKeepsTheList() async throws {
        let script = ScriptedProvider(Self.tables)
        let (window, textView, model) = try await hosted("select ", script.provider, height: 120)
        defer { window.close() }
        let scrollView = try #require(textView.enclosingScrollView)
        scrollView.scrollerStyle = .legacy
        scrollView.tile()
        let width = scrollView.contentView.frame.width
        textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: String(repeating: "\n", count: 12))
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText("o", replacementRange: textView.selectedRange())
        #expect(panel(of: window) != nil)
        #expect(try await settle(window) { scrollView.contentView.frame.width < width }, "the scroller takes its room")
        try await catchUp(window, model, textView)
        #expect(panel(of: window) != nil, "and the list is still open")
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
        #expect(try await settle(window) { (window.contentView.flatMap(find)?.visibleRect.height ?? 0) > 0 })
        let textView = try #require(window.contentView.flatMap(find))
        window.makeFirstResponder(textView)
        for key in ["o", "r", "d"] {
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            textView.insertText(key, replacementRange: textView.selectedRange())
            #expect(panel(of: window) != nil)
            try await catchUp(window, model, textView)
            #expect(panel(of: window) != nil, "still open once SwiftUI has caught up with \(key)")
        }
        #expect(model.text == "select ord")
        textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(model.text == "select orders")
        #expect(model.selection == NSRange(location: 13, length: 0))
        try await catchUp(window, model, textView)
        #expect(textView.string == "select orders")
        textView.insertText(" ", replacementRange: textView.selectedRange())
        textView.insertText("c", replacementRange: textView.selectedRange())
        #expect(panel(of: window) != nil)
        model.isShown = false
        #expect(try await settle(window) { panel(of: window) == nil })
    }
}

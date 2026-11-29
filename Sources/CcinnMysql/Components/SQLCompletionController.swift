import AppKit
import CcinnMysqlKit

/// Answers one completion request: calls `deliver` with what is known (before returning whenever that is cheap), and
/// again once missing schema has loaded. The task, if any, is that later part; the editor cancels it when the answer is
/// no longer wanted.
typealias CompletionProvider = @MainActor (_ request: CompletionRequest,
                                           _ deliver: @escaping @MainActor (CompletionResult) -> Void) -> Task<Void, Never>?

/// What the completion needs of the editor it belongs to.
@MainActor
protocol SQLCompletionHost: AnyObject {
    var completionTextView: SQLTextView? { get }
    var completionProvider: CompletionProvider? { get }
    var acceptsCompletion: Bool { get }
    /// Edits the editor has not reported yet: the text is ahead of everything the completion knows.
    var hasPendingEdits: Bool { get }
    /// The statement at `cursor`: from its start to the start of the next one. Statement starts are token boundaries,
    /// so this part lexes as the whole text does. `nil` when statements are not known.
    func completionStatementRange(at cursor: Int) -> Range<Int>?
}

/// The completion of one editor: when the list opens, what it shows while a name is typed, and how an item is accepted.
@MainActor
final class SQLCompletionController {
    private weak var host: (any SQLCompletionHost)?
    private var task: Task<Void, Never>?
    private let listModel = CompletionListModel()
    private var panel: CompletionPanel?
    /// The list for the name being typed, narrowed to the current text; kept while the panel is hidden (no match,
    /// nothing typed yet) so the next key can bring it back without asking the engine.
    private var activeCompletion: ActiveCompletion?
    /// The request in flight; its answers apply while no edit touched the text before its name.
    private var pendingCompletion: PendingCompletion?
    private var requestCounter: UInt64 = 0
    /// Where the cursor was at the last completion event; a selection change elsewhere ends the completion.
    private var completionCursor: Int?
    /// What the last edit inserted, as far as it was typed.
    var lastInserted = ""

    init(host: any SQLCompletionHost) {
        self.host = host
        listModel.onAccept = { [weak self] item in self?.accept(item) }
    }

    private var textView: SQLTextView? { host?.completionTextView }

    /// Handles a key command while the list is open; `false` leaves it to the editor.
    func handleCommand(_ selector: Selector) -> Bool {
        guard panel?.isVisible == true else { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            listModel.move(1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            listModel.move(-1)
            return true
        case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)):
            listModel.move(8)
            return true
        case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)):
            listModel.move(-8)
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
            if let item = listModel.selectedItem { accept(item) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            hide()
            return true
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveRight(_:)):
            hide()
            return false
        default:
            return false
        }
    }

    /// The selection moved without an edit: any move away from the name ends its completion.
    func selectionDidChange(to range: NSRange) {
        if let cursor = completionCursor, range != NSRange(location: cursor, length: 0) { hide() }
    }

    /// The engine's answer for the name being typed, narrowed to the current text.
    private struct ActiveCompletion {
        var result: CompletionResult
        /// Opened by ⌃Space or after a dot: listed before anything is typed.
        var opensWithoutPrefix: Bool
    }

    /// A request in flight. Its answers describe the text it was made for; they still apply to the current text
    /// while every edit since was at or after the start of their name.
    private struct PendingCompletion {
        let id: UInt64
        /// Where the name at the request's cursor starts (letters, digits and a back-quote before the cursor).
        let nameStart: Int
        let opensWithoutPrefix: Bool
        /// Where the earliest edit since the request starts; `Int.max` while there is none.
        var earliestEdit = Int.max
    }

    /// What was typed, as far as completion cares.
    private enum TypedInput {
        case nameCharacter, backQuote, dot, space, deletion, other

        init(_ typed: String) {
            switch typed {
            case "": self = .deletion
            case "`", "``": self = .backQuote
            case ".": self = .dot
            case " ": self = .space
            default:
                let isName = typed.count == 1 && typed.unicodeScalars.allSatisfy {
                    CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "$"
                }
                self = isName ? .nameCharacter : .other
            }
        }
    }

    /// The editor inserted `opener` and its closer and put the caret between them: a back-quote opens a quoted name.
    func didInsertPair(_ opener: String) {
        guard opener == "`", host?.completionProvider != nil, let textView, host?.acceptsCompletion == true, !textView.hasMarkedText(),
              textView.selectedRange().length == 0 else { return }
        requestCompletion(opensWithoutPrefix: false)
    }

    func openExplicitly() {
        hide()
        guard let textView, host?.acceptsCompletion == true, textView.selectedRange().length == 0, !textView.hasMarkedText() else { return }
        requestCompletion(opensWithoutPrefix: true)
    }

    /// The items the popup lists; `nil` while it is hidden.
    var visibleItems: [CompletionItem]? { panel?.isVisible == true ? listModel.items : nil }

    /// Follows an edit: the open list narrows at once while the same name is typed or deleted; a name starting, a
    /// dot or a space asks the engine. Return and Tab never open a list: Return is pressed twice for a blank line,
    /// and the second press would take the list's first item.
    func didEdit(_ edits: [SQLTextEdit]) {
        let earliest = edits.map(\.range.lowerBound).min() ?? Int.max
        if var pending = pendingCompletion {
            pending.earliestEdit = min(pending.earliestEdit, earliest)
            pendingCompletion = pending
        }
        if let active = activeCompletion, earliest < active.result.replacementRange.lowerBound {
            hide() // the text before the name changed: the list describes other text
        }
        guard host?.completionProvider != nil, let textView, host?.acceptsCompletion == true, !textView.hasMarkedText() else {
            return hide()
        }
        let selection = textView.selectedRange()
        guard selection.length == 0 else { return hide() }
        completionCursor = selection.location
        // The editor's own back-quote pair: the caret moves between the quotes after this edit (`didInsertPair`).
        if textView.isInsertingPair { return hide() }
        switch TypedInput(lastInserted) {
        case .nameCharacter:
            if activeCompletion != nil {
                if narrowActiveCompletion() { return }
            } else if let pending = pendingCompletion, pending.earliestEdit >= pending.nameStart,
                      selection.location >= pending.nameStart {
                return // the request in flight answers for this name; its answer is narrowed to this text
            }
            hide()
            requestCompletion(opensWithoutPrefix: false)
        case .deletion:
            if activeCompletion != nil {
                if !narrowActiveCompletion() { hide() }
            } else if let pending = pendingCompletion, pending.earliestEdit >= pending.nameStart,
                      selection.location >= pending.nameStart {
                return // still the name the request in flight answers for
            } else {
                hide()
            }
        case .backQuote, .space:
            // A space ends the name being completed: its list must not stay up, or be accepted, while the next
            // position is computed. Where a name must follow (`FROM `, `` FROM ` ``), the new list opens.
            hide()
            requestCompletion(opensWithoutPrefix: false)
        case .dot:
            hide()
            requestCompletion(opensWithoutPrefix: true)
        case .other:
            hide()
        }
    }

    /// Narrows the active list to the text at the cursor; `false` (and nothing changed) when the cursor left its name.
    private func narrowActiveCompletion() -> Bool {
        guard let active = activeCompletion, let textView, let storage = textView.textStorage else { return false }
        let cursor = textView.selectedRange().location
        guard let narrowed = active.result.narrowed(in: storage.mutableString, cursor: cursor) else { return false }
        activeCompletion?.result = narrowed
        completionCursor = cursor
        present()
        return true
    }

    private func requestCompletion(opensWithoutPrefix: Bool) {
        guard let provider = host?.completionProvider, let textView, let storage = textView.textStorage else { return }
        task?.cancel()
        let source = storage.mutableString
        let cursor = textView.selectedRange().location
        // The engine needs only the statement at the cursor: a request costs the statement, not the script.
        let statement = host?.completionStatementRange(at: cursor) ?? 0..<source.length
        let start = min(statement.lowerBound, cursor)
        let end = max(statement.upperBound, cursor)
        guard end <= source.length else { return }
        let text = source.substring(with: NSRange(location: start, length: end - start))
        requestCounter &+= 1
        let id = requestCounter
        pendingCompletion = PendingCompletion(id: id, nameStart: CompletionResult.nameStart(in: source, before: cursor),
                                              opensWithoutPrefix: opensWithoutPrefix)
        completionCursor = cursor
        task = provider(CompletionRequest(text: text, cursor: cursor - start, invocation: opensWithoutPrefix ? 1 : 0)) { [weak self] result in
            self?.apply(result.shifted(by: start), request: id)
        }
    }

    /// An answer for request `id`, narrowed to the text typed since; dropped if the text before its name changed.
    private func apply(_ result: CompletionResult, request id: UInt64) {
        guard let pending = pendingCompletion, pending.id == id, let textView, let storage = textView.textStorage,
              !textView.hasMarkedText() else { return }
        guard pending.earliestEdit >= result.replacementRange.lowerBound else { return hide() }
        let selection = textView.selectedRange()
        guard selection.length == 0, let narrowed = result.narrowed(in: storage.mutableString, cursor: selection.location) else {
            return hide()
        }
        activeCompletion = ActiveCompletion(result: narrowed, opensWithoutPrefix: pending.opensWithoutPrefix)
        completionCursor = selection.location
        present()
    }

    /// Shows the active list, or hides the panel (keeping the list) when there is nothing worth showing.
    private func present() {
        guard let active = activeCompletion else { return hidePanel() }
        let result = active.result
        let exactOnly = result.items.count == 1 && result.items[0].label.caseInsensitiveCompare(result.prefix) == .orderedSame
        let opensWithoutPrefix = active.opensWithoutPrefix || result.expectsObjectName
        if result.items.isEmpty || exactOnly || (result.prefix.isEmpty && !opensWithoutPrefix) {
            hidePanel()
        } else {
            showPanel(result)
        }
    }

    private func showPanel(_ result: CompletionResult) {
        guard let textView, let window = textView.window else { return }
        listModel.update(items: result.items, prefix: result.prefix)
        let panel = panel ?? CompletionPanel(model: listModel)
        self.panel = panel
        let anchor = textView.firstRect(forCharacterRange: NSRange(location: result.replacementRange.lowerBound, length: 0), actualRange: nil)
        let size = listModel.preferredSize
        var origin = NSPoint(x: anchor.minX - 28, y: anchor.minY - size.height - 3)
        if let screen = window.screen?.visibleFrame {
            if origin.y < screen.minY { origin.y = anchor.maxY + 3 }
            origin.x = min(max(screen.minX, origin.x), screen.maxX - size.width)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    private func hidePanel() {
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// Ends the completion: no list, no request.
    func hide() {
        task?.cancel()
        task = nil
        pendingCompletion = nil
        activeCompletion = nil
        completionCursor = nil
        listModel.reset()
        hidePanel()
    }

    /// Replaces the whole name at the cursor with `item`, from the list for exactly the current text.
    private func accept(_ item: CompletionItem) {
        guard let textView, let active = activeCompletion, host?.hasPendingEdits == false,
              textView.selectedRange() == NSRange(location: completionCursor ?? -1, length: 0) else { return }
        let replacement = active.result.replacementRange
        let range = NSRange(location: replacement.lowerBound, length: replacement.count)
        hide()
        guard NSMaxRange(range) <= (textView.string as NSString).length else { return }
        if item.kind == .function {
            let name = item.insertText.hasSuffix("(") ? String(item.insertText.dropLast()) : item.insertText
            textView.insertText(name + "()", replacementRange: range)
            let caret = textView.selectedRange().location
            textView.setSelectedRange(NSRange(location: max(0, caret - 1), length: 0))
        } else {
            textView.insertText(item.insertText, replacementRange: range)
        }
        lastInserted = ""
    }
}

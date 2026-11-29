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
    /// `item` was inserted.
    func completionAccepted(_ item: CompletionItem)
    /// Edits the editor has not reported yet: the text is ahead of everything the completion knows.
    var hasPendingEdits: Bool { get }
    /// The statement at `cursor`: from its start to the start of the next one. Statement starts are token boundaries,
    /// so this part lexes as the whole text does. `nil` when statements are not known.
    func completionStatementRange(at cursor: Int) -> Range<Int>?
}

/// Told when the user's input into a text view is done with: the text, the selection and the scroll position are final.
@MainActor
protocol SQLTextInputObserver: AnyObject {
    func textInputDidEnd(_ input: SQLTextView.Input)
}

/// The completion of one editor: when the list opens, what it shows while a name is typed, and how an item is accepted.
///
/// An edit is reported by the text view's delegate, in the middle of a key event (`didEdit`); it is followed when the
/// key is done with (`textInputDidEnd`): the caret is where it ends up then, and the scroll that brings it into view,
/// which would close a list opened before it, has happened.
@MainActor
final class SQLCompletionController: SQLTextInputObserver {
    /// Whether lists open on their own; off, only ⌃Space opens one.
    var suggestsWhileTyping: @MainActor () -> Bool = { CompletionPreferences.current.suggestsWhileTyping }
    /// Says a text to VoiceOver; `nil`: as the panel does.
    var announce: (@MainActor (String) -> Void)? {
        didSet { panel?.announce = announce }
    }
    /// What the last edit inserted, as far as it was typed.
    var lastInserted = ""

    private weak var host: (any SQLCompletionHost)?
    private var task: Task<Void, Never>?
    private var list = CompletionList()
    private var panel: CompletionPanel?
    private var placement = CompletionPlacement()
    private let dismissal = CompletionDismissal()
    /// The list for the name being typed, narrowed to the current text; kept while the panel is hidden (no match,
    /// nothing typed yet) so the next key can bring it back without asking the engine.
    private var activeCompletion: ActiveCompletion?
    /// The request in flight; its answers apply while no edit touched the text before its name.
    private var pendingCompletion: PendingCompletion?
    /// The name whose list the user closed with Escape.
    private var dismissedName: DismissedName?
    private var requestCounter: UInt64 = 0
    /// Where the cursor was at the last completion event; a selection change elsewhere ends the completion.
    private var completionCursor: Int?
    /// The text changed in the input being handled, and that is not followed yet.
    private var hasUnfollowedEdit = false
    /// The opener the editor inserted with its closer in the input being handled.
    private var insertedPair: String?
    private var isAccepting = false

    init(host: any SQLCompletionHost) {
        self.host = host
        attach()
        DispatchQueue.main.async { [weak self] in self?.preparePanel() }
    }

    deinit {
        // The editor went away without closing its list.
        let panel = panel
        let dismissal = dismissal
        Task { @MainActor in
            dismissal.stop()
            panel?.dismiss()
        }
    }

    private var textView: SQLTextView? { host?.completionTextView }

    private func attach() {
        if let textView, textView.inputObserver !== self { textView.inputObserver = self }
    }

    private var isListOpen: Bool { panel?.isVisible == true }

    /// The items the popup lists; `nil` while it is hidden.
    var visibleItems: [CompletionItem]? { isListOpen ? list.items : nil }

    // MARK: State

    /// The engine's answer for the name being typed, narrowed to the current text.
    private struct ActiveCompletion {
        var result: CompletionResult
        let opening: Opening
    }

    /// A request in flight. Its answers describe the text it was made for; they still apply to the current text
    /// while every edit since was at or after the start of their name.
    private struct PendingCompletion {
        let id: UInt64
        /// Where the name at the request's cursor starts (letters, digits and a back-quote before the cursor).
        let nameStart: Int
        let opening: Opening
        /// The list that is open meanwhile is the same one, to be searched wider.
        let replacesOpenList: Bool
        /// Where the earliest edit since the request starts; `Int.max` while there is none.
        var earliestEdit = Int.max

        /// Whether its answer will be for the name the cursor is in.
        func answers(cursor: Int) -> Bool { earliestEdit >= nameStart && cursor >= nameStart }
    }

    /// Why a list opens.
    private struct Opening {
        let invocation: Int
        /// Listed before anything is typed, the first item selected, whatever the answer's `autoOpen`.
        let opensWithoutPrefix: Bool

        /// A name is typed, or a position reached (a space, a comma, a parenthesis).
        static let typing = Opening(invocation: 0, opensWithoutPrefix: false)
        /// A back-quote: only a name can follow.
        static let quotedName = Opening(invocation: 0, opensWithoutPrefix: true)
        static func asked(_ invocation: Int) -> Opening { Opening(invocation: invocation, opensWithoutPrefix: true) }
    }

    private struct DismissedName {
        private(set) var start: Int

        /// The name from `start` to `cursor`; `nil` where none is typed yet.
        init?(start: Int, cursor: Int, in text: NSString) {
            guard start >= 0, start < cursor, cursor <= text.length else { return nil }
            self.start = start
        }

        /// Whether `cursor` still is in the name.
        func contains(_ cursor: Int, in text: NSString) -> Bool {
            guard start < cursor, cursor <= text.length else { return false }
            return CompletionResult.nameStart(in: text, before: cursor) == start
                || SQLCompletionController.isInQuotedName(startingAt: start, cursor, in: text)
        }

        /// Follows `edit`; `false` when it touched the start of the name: what stands there now is another one.
        mutating func follow(_ edit: SQLTextEdit) -> Bool {
            if edit.range.lowerBound > start { return true }
            guard edit.range.upperBound <= start else { return false }
            start += edit.replacementLength - edit.range.count
            return true
        }
    }

    /// What an input means to the completion.
    private enum TypedInput {
        /// Letters and digits, typed or committed by an input method.
        case name
        /// A back-quote with its closer: the name goes between them.
        case quotePair
        case dot
        /// A space, a comma, a parenthesis: names may be offered before anything is typed.
        case position
        case deletion, other

        init(_ input: SQLTextView.Input, inserted: String) {
            switch (input, inserted) {
            case (.command, _): self = .other
            case (.deletion, ""), (.typing, ""): self = .deletion
            case (.deletion, _): self = .other
            case (.typing, "."): self = .dot
            case (.typing, " "), (.typing, ","), (.typing, "("): self = .position
            case (.typing, _): self = inserted.unicodeScalars.allSatisfy(Self.isNameCharacter) ? .name : .other
            }
        }

        /// The editor inserted `opener` with its closer.
        static func pair(_ opener: String) -> TypedInput {
            // Unlike this one, a back-quote alone runs to the next one on the line: a list would replace all that text.
            opener == "`" ? .quotePair : TypedInput(.typing, inserted: opener)
        }

        /// Continues the name at the cursor, whatever that is.
        var belongsToNames: Bool {
            switch self {
            case .name, .deletion: true
            case .quotePair, .dot, .position, .other: false
            }
        }

        private static func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "$"
        }
    }

    // MARK: Keys

    /// Handles a key command while the list is open; `false` leaves it to the editor.
    func handleCommand(_ selector: Selector) -> Bool {
        guard isListOpen else {
            // Escape also calls off a list on its way.
            if selector == #selector(NSResponder.cancelOperation(_:)), pendingCompletion != nil { dismiss() }
            return false
        }
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1, wrapping: true)
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1, wrapping: true)
        case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)):
            moveSelection(by: CompletionPanel.visibleRows - 1, wrapping: false)
        case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)):
            moveSelection(by: 1 - CompletionPanel.visibleRows, wrapping: false)
        case #selector(NSResponder.insertNewline(_:)):
            // Nothing selected, or the name already is what the item would write: the key breaks the line.
            if let item = list.selectedItem, accept(item) { return true }
            hide()
            return false
        case #selector(NSResponder.insertTab(_:)):
            if let item = list.selectedItem ?? list.items.first, accept(item) { return true }
            hide()
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
        default:
            if Self.leavesTheName(selector) { hide() }
            return false
        }
        return true
    }

    /// Everything but deletions, which are followed, moves the caret or inserts something that is no name.
    private static func leavesTheName(_ selector: Selector) -> Bool {
        if selector == #selector(NSResponder.complete(_:)) { return false }
        let name = NSStringFromSelector(selector)
        return name != "noop:" && !SQLTextView.isDeletion(selector)
    }

    private func moveSelection(by delta: Int, wrapping: Bool) {
        list.moveSelection(by: delta, wrapping: wrapping)
        panel?.select(list.selectedIndex)
    }

    // MARK: Following the editor

    /// The selection moved without an edit: any move away from the name ends its completion.
    func selectionDidChange(to range: NSRange) {
        guard let textView, textView.input == nil else { return } // looked at when the input is done with
        endCompletionOutsideItsName(range, in: textView)
    }

    private func endCompletionOutsideItsName(_ selection: NSRange, in textView: SQLTextView) {
        if let cursor = completionCursor, selection != NSRange(location: cursor, length: 0) { hide() }
        if let dismissedName, let storage = textView.textStorage,
           selection.length > 0 || !dismissedName.contains(selection.location, in: storage.mutableString) {
            self.dismissedName = nil
        }
    }

    /// The editor inserted `opener` and its closer and put the caret between them.
    func didInsertPair(_ opener: String) { insertedPair = opener }

    /// The text changed. Keys are followed once they are done with; any other change (undo, a paste, find and replace,
    /// a formatter) ends the completion.
    func didEdit(_ edits: [SQLTextEdit]) {
        guard !isAccepting else { return }
        attach()
        let earliest = edits.map(\.range.lowerBound).min() ?? Int.max
        if var pending = pendingCompletion {
            pending.earliestEdit = min(pending.earliestEdit, earliest)
            pendingCompletion = pending
        }
        if let active = activeCompletion, earliest < active.result.replacementRange.lowerBound {
            activeCompletion = nil // the text before the name changed: the list describes other text
        }
        for edit in edits where dismissedName?.follow(edit) == false { dismissedName = nil }
        guard textView?.input != nil else { return hide() }
        hasUnfollowedEdit = true
    }

    func textInputDidEnd(_ input: SQLTextView.Input) {
        let pair = insertedPair
        let edited = hasUnfollowedEdit
        insertedPair = nil
        hasUnfollowedEdit = false
        guard let textView else { return hide() }
        if let pair {
            follow(.pair(pair))
        } else if edited {
            follow(TypedInput(input, inserted: lastInserted))
        } else {
            endCompletionOutsideItsName(textView.selectedRange(), in: textView)
        }
    }

    /// Follows an input: the open list narrows at once while the same name is typed or deleted; a name starting, a
    /// dot, a space, a comma or an opening parenthesis asks the engine. Return and Tab never open a list: Return is
    /// pressed twice for a blank line, and the second press would take the list's first item.
    private func follow(_ typed: TypedInput) {
        guard let host, host.completionProvider != nil, host.acceptsCompletion, let textView, let storage = textView.textStorage,
              !textView.hasMarkedText() else { return hide() }
        let selection = textView.selectedRange()
        guard selection.length == 0 else { return hide() }
        let text = storage.mutableString
        if let dismissedName {
            if dismissedName.contains(selection.location, in: text) { return hide() }
            self.dismissedName = nil
        }
        if typed.belongsToNames || isCompletingQuotedName(at: selection.location, in: text) {
            if narrowActiveCompletion() || awaitsAnswer(at: selection.location) { return }
        }
        switch typed {
        case .name:
            ask(.typing)
        case .deletion:
            hide()
        case .quotePair:
            ask(.quotedName)
        case .dot:
            ask(.asked(1))
        case .position:
            // A space ends the name being completed: its list must not stay up, or be accepted, while the next
            // position is computed. Right before a name, a list would replace that name.
            if startsName(at: selection.location, in: text) { hide() } else { ask(.typing) }
        case .other:
            hide()
        }
    }

    /// Between quotes everything belongs to the name, spaces too.
    private func isCompletingQuotedName(at cursor: Int, in text: NSString) -> Bool {
        guard let start = activeCompletion?.result.replacementRange.lowerBound ?? pendingCompletion?.nameStart else { return false }
        return Self.isInQuotedName(startingAt: start, cursor, in: text)
    }

    /// A name the engine, or `CompletionResult.nameStart`, found at `start`: a quote there opens it (under ANSI_QUOTES `"` too).
    private nonisolated static func isInQuotedName(startingAt start: Int, _ cursor: Int, in text: NSString) -> Bool {
        guard start >= 0, start < cursor, cursor <= text.length else { return false }
        let quote = text.character(at: start)
        guard quote == 0x60 || quote == 0x22 else { return false }
        return !((start + 1)..<cursor).contains { [quote, 0x0A, 0x0D].contains(text.character(at: $0)) }
    }

    private func startsName(at index: Int, in text: NSString) -> Bool {
        index < text.length && CompletionResult.nameStart(in: text, before: index + 1) <= index
    }

    /// Whether the request in flight answers for the name at `cursor`: its answer is narrowed to the text then.
    private func awaitsAnswer(at cursor: Int) -> Bool {
        guard activeCompletion == nil, let pendingCompletion, pendingCompletion.answers(cursor: cursor) else { return false }
        completionCursor = cursor
        return true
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

    // MARK: Asking

    /// ⌃Space. Pressed again for the same name, it searches wider.
    func openExplicitly() {
        attach()
        dismissedName = nil
        guard let host, host.acceptsCompletion, let textView, textView.selectedRange().length == 0, !textView.hasMarkedText() else {
            return hide()
        }
        textView.scrollRangeToVisible(textView.selectedRange())
        let earlier = activeCompletion?.opening.invocation ?? pendingCompletion?.opening.invocation ?? 0
        request(.asked(earlier > 0 ? 2 : 1), keepingList: activeCompletion != nil)
    }

    /// Asks on the completion's own account, if lists may open on their own.
    private func ask(_ opening: Opening) {
        if suggestsWhileTyping() { request(opening) } else { hide() }
    }

    /// `keepingList`: the open list stays until the answer, which is for the same name, replaces it. Otherwise it belongs
    /// to another name and goes: when the answer comes before the provider returns, its content is replaced in place.
    private func request(_ opening: Opening, keepingList: Bool = false) {
        guard let provider = host?.completionProvider, let textView, let storage = textView.textStorage else { return hide() }
        task?.cancel()
        task = nil
        if !keepingList { forgetName() }
        let source = storage.mutableString
        let cursor = textView.selectedRange().location
        // The engine needs only the statement at the cursor: a request costs the statement, not the script.
        let statement = host?.completionStatementRange(at: cursor) ?? 0..<source.length
        let start = max(0, min(statement.lowerBound, cursor))
        let end = max(statement.upperBound, cursor)
        guard end <= source.length else { return hide() }
        requestCounter &+= 1
        let id = requestCounter
        pendingCompletion = PendingCompletion(id: id, nameStart: CompletionResult.nameStart(in: source, before: cursor),
                                              opening: opening, replacesOpenList: keepingList)
        completionCursor = cursor
        watchForDismissal(textView)
        let text = source.substring(with: NSRange(location: start, length: end - start))
        let request = CompletionRequest(text: text, cursor: cursor - start, invocation: opening.invocation)
        let rest = provider(request) { [weak self] result in
            self?.apply(result.shifted(by: start), request: id)
        }
        guard pendingCompletion?.id == id else {
            rest?.cancel() // answered meanwhile, and that ended the completion
            return
        }
        task = rest
        if activeCompletion == nil { hidePanel() }
    }

    private func watchForDismissal(_ textView: SQLTextView) {
        dismissal.start(for: textView, belongsToList: { [weak self] event in
            guard let panel = self?.panel else { return false }
            return event.window === panel
        }, onDismiss: { [weak self] in
            guard let self, !self.isAccepting else { return }
            self.hide()
        })
    }

    /// An answer for request `id`, narrowed to the text typed since; dropped if the text before its name changed.
    private func apply(_ result: CompletionResult, request id: UInt64) {
        guard let pending = pendingCompletion, pending.id == id else { return }
        guard let host, host.acceptsCompletion, !host.hasPendingEdits, pending.earliestEdit >= result.replacementRange.lowerBound,
              let textView, let storage = textView.textStorage, !textView.hasMarkedText() else { return hide() }
        let selection = textView.selectedRange()
        guard selection.length == 0, let narrowed = result.narrowed(in: storage.mutableString, cursor: selection.location) else {
            return hide()
        }
        activeCompletion = ActiveCompletion(result: narrowed, opening: pending.opening)
        completionCursor = selection.location
        present(keepingSelection: pending.replacesOpenList)
    }

    // MARK: Showing

    /// Shows the active list, or hides the panel (keeping the list) when there is nothing worth showing.
    private func present(keepingSelection: Bool = false) {
        guard let active = activeCompletion, let textView, !active.result.items.isEmpty, !isTypedInFull(active.result, in: textView),
              !runsIntoAnotherName(active.result, in: textView), let selection = initialSelection(of: active) else { return hidePanel() }
        list.update(items: active.result.items, prefix: active.result.prefix, selecting: selection, keepingSelection: keepingSelection)
        showPanel(at: active.result.replacementRange.lowerBound, of: textView)
    }

    /// `nil`: the list does not open.
    private func initialSelection(of active: ActiveCompletion) -> CompletionList.InitialSelection? {
        if !active.result.prefix.isEmpty || active.opening.opensWithoutPrefix { return .first }
        switch active.result.autoOpen {
        case .immediately: return .first
        case .softly: return CompletionList.InitialSelection.none
        case .whenTyping: return nil
        }
    }

    /// The only item is the name as it stands: there is nothing left to complete.
    private func isTypedInFull(_ result: CompletionResult, in textView: SQLTextView) -> Bool {
        guard result.items.count == 1, let only = result.items.first,
              only.label.caseInsensitiveCompare(result.prefix) == .orderedSame,
              let storage = textView.textStorage, result.replacementRange.upperBound <= storage.length else { return false }
        let name = storage.mutableString.substring(with: NSRange(result.replacementRange))
        return only.insertText.caseInsensitiveCompare(name) == .orderedSame
    }

    /// The quoted name has no closing quote of its own: it ends at the opening quote of a later name on its line, and an
    /// item would replace everything up to there. Told by the quotes after the caret: the closing one and pairs make an
    /// odd number.
    private func runsIntoAnotherName(_ result: CompletionResult, in textView: SQLTextView) -> Bool {
        guard result.isQuoted, let text = textView.textStorage?.mutableString, result.replacementRange.lowerBound >= 0,
              result.replacementRange.lowerBound < text.length else { return false }
        let quote = text.character(at: result.replacementRange.lowerBound)
        var quotes = 0
        var index = max(0, textView.selectedRange().location)
        while index < text.length {
            let unit = text.character(at: index)
            if unit == 0x0A || unit == 0x0D { break }
            if unit == quote { quotes += 1 }
            index += 1
        }
        return quotes > 0 && quotes.isMultiple(of: 2)
    }

    private func showPanel(at location: Int, of textView: SQLTextView) {
        let anchor = textView.firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)
        guard let window = textView.window, Self.isInView(anchor, of: textView), let screen = Self.screen(showing: anchor, of: window) else {
            return hidePanel()
        }
        let panel = panel ?? makePanel()
        panel.show(list, startingOver: !placement.isChosen)
        guard let frame = placement.frame(for: panel.fittingContentSize, at: anchor, in: screen.visibleFrame) else { return hidePanel() }
        panel.open(over: textView, frame: frame)
        watchForDismissal(textView)
    }

    /// Whether the line at `anchor` (screen coordinates; zero for text out of view) shows in `textView`.
    private static func isInView(_ anchor: NSRect, of textView: SQLTextView) -> Bool {
        guard anchor.height > 0, let window = textView.window else { return false }
        let line = textView.convert(window.convertFromScreen(anchor), from: nil)
        let visible = textView.visibleRect
        return line.maxY > visible.minY && line.minY < visible.maxY
    }

    /// The screen the caret is on: a window may span two.
    private static func screen(showing anchor: NSRect, of window: NSWindow) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(anchor.origin) } ?? window.screen ?? NSScreen.main
    }

    private func makePanel() -> CompletionPanel {
        let panel = CompletionPanel()
        panel.onSelect = { [weak self] row in
            guard let self else { return }
            list.select(row)
            self.panel?.select(list.selectedIndex)
        }
        panel.onAccept = { [weak self] item in
            guard let self, isListOpen, item == list.selectedItem else { return }
            if !accept(item) { hide() }
        }
        panel.announce = announce
        self.panel = panel
        return panel
    }

    /// Builds the panel ahead of the first list, whose key would pay for it.
    private func preparePanel() {
        if panel == nil, host?.completionProvider != nil { makePanel().prepare() }
    }

    private func hidePanel() {
        guard let panel, panel.isVisible || panel.parent != nil else { return }
        panel.dismiss()
        list.reset()
    }

    // MARK: Ending

    /// Forgets the name being completed; what the panel shows is the caller's business.
    private func forgetName() {
        pendingCompletion = nil
        activeCompletion = nil
        completionCursor = nil
        list.reset()
        placement = CompletionPlacement()
    }

    /// Ends the completion: no list, no request.
    func hide() {
        task?.cancel()
        task = nil
        forgetName()
        hidePanel()
        dismissal.stop()
    }

    /// The user does not want a list for this name.
    private func dismiss() {
        let start = activeCompletion?.result.replacementRange.lowerBound ?? pendingCompletion?.nameStart
        if let start, let textView, let storage = textView.textStorage {
            dismissedName = DismissedName(start: start, cursor: textView.selectedRange().location, in: storage.mutableString)
        }
        hide()
    }

    // MARK: Accepting

    /// Replaces the whole name at the cursor with `item`, from the list for exactly the current text. `false` when that
    /// would change nothing, or cannot be done; the list is still open then.
    private func accept(_ item: CompletionItem) -> Bool {
        guard let textView, let storage = textView.textStorage, let active = activeCompletion, let host, host.acceptsCompletion,
              !host.hasPendingEdits, !textView.hasMarkedText(), let cursor = completionCursor,
              textView.selectedRange() == NSRange(location: cursor, length: 0),
              let edit = CompletionEdit(accepting: item, replacing: active.result.replacementRange, in: storage.mutableString),
              edit.changes(storage.mutableString, caret: cursor) else { return false }
        task?.cancel()
        task = nil
        forgetName()
        isAccepting = true
        let changed = textView.insertCompletion(edit)
        isAccepting = false
        lastInserted = ""
        // Before the next request: what it needs is being loaded then.
        if changed { host.completionAccepted(item) }
        guard changed, item.continues else {
            hide()
            return changed
        }
        let caret = textView.selectedRange().location
        let followsDot = caret > 0 && caret <= storage.length && storage.mutableString.character(at: caret - 1) == 0x2E
        ask(followsDot ? .asked(1) : .typing)
        return true
    }
}

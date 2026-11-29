import AppKit
import CcinnMysqlKit
import SwiftUI

/// Lets a model read the editor's live text and change it the way typing does: one undoable edit that the editor's
/// edit tracking (and so the diagnostics) sees.
@MainActor
final class SQLEditorController {
    weak var textView: SQLTextView?

    /// The editor's own text and selection. The model's binding can lag behind them (an input method composing, edits
    /// not yet reported), so work that edits the text starts from these.
    struct Snapshot {
        let text: String
        let selection: NSRange
        let isComposing: Bool
    }

    /// What became of a replacement; only `replaced` changed the text.
    enum ReplaceOutcome: Equatable {
        case replaced
        /// An input method is composing: it owns the text until it commits.
        case composing
        /// The editor no longer shows exactly the text the edit was made for.
        case textChanged
        /// The editor does not accept edits.
        case readOnly
        case noEditor
    }

    var snapshot: Snapshot? {
        textView.map { Snapshot(text: $0.string, selection: $0.selectedRange(), isComposing: $0.hasMarkedText()) }
    }

    /// Replaces `range` of `source` and selects `selection`, only if the editor still shows exactly `source`.
    @discardableResult
    func replace(_ range: NSRange, of source: String, with replacement: String, actionName: String, selecting selection: NSRange) -> ReplaceOutcome {
        guard let textView else { return .noEditor }
        return textView.replace(range, of: source, with: replacement, actionName: actionName, selecting: selection)
    }
}

/// SQL editor on NSTextView: lexer-driven highlighting, line numbers, current-statement highlight,
/// diagnostics (underlines and inline messages), bracket/quote pairing, comment toggling and
/// context-aware completion.
struct SQLEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    var isEditable = true
    var fontSize: CGFloat = 13
    var showsLineNumbers = true
    var highlightsCurrentStatement = true
    /// Diagnostics of `text` (UTF-16 ranges), underlined and shown at the end of their line.
    var diagnostics: [SQLDiagnostic] = []
    var completionProvider: CompletionProvider?
    /// Told of every item inserted from a completion list.
    var onCompletionAccepted: (@MainActor (CompletionItem) -> Void)?
    /// Edits made by the user, reported before `text` is updated (see `SQLTabModel.editorDidEdit`).
    var onEdit: (@MainActor ([SQLTextEdit]) -> Void)?
    var focusOnAppear = false
    var controller: SQLEditorController?
    /// How the session lexes SQL (NO_BACKSLASH_ESCAPES, ANSI_QUOTES): highlighting and statements follow it.
    var lexingMode: SQLLexingMode = .standard

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let textView = SQLTextView(frame: .zero)
        textView.coordinator = context.coordinator
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.typingAttributes = Coordinator.baseAttributes(fontSize: fontSize)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 2
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isEditable = isEditable
        scrollView.documentView = textView

        if showsLineNumbers {
            let ruler = LineNumberRulerView(textView: textView, scrollView: scrollView)
            scrollView.verticalRulerView = ruler
            scrollView.hasVerticalRuler = true
            scrollView.rulersVisible = true
            context.coordinator.ruler = ruler
        }

        context.coordinator.textView = textView
        controller?.textView = textView
        textView.string = text
        textView.textStorage?.delegate = context.coordinator
        context.coordinator.diagnostics = diagnostics
        context.coordinator.rehighlight()
        context.coordinator.observeScrolling(of: scrollView)
        if focusOnAppear {
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.hideCompletions()
    }

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate, SQLCompletionHost {
        var parent: SQLEditor
        weak var textView: SQLTextView?
        weak var ruler: LineNumberRulerView?
        var isApplyingBinding = false
        var isTrackingSelection = false
        /// The editor's own copy, moved with every edit immediately so markers never lag behind typing;
        /// replaced by the model's list whenever the two differ.
        var diagnostics: [SQLDiagnostic] = [] {
            didSet {
                guard diagnostics != oldValue else { return }
                textView?.inlineDiagnostics = diagnostics
                // Lines whose message disappeared are not otherwise invalidated.
                textView?.needsDisplay = true
            }
        }
        private var pendingEdits: [SQLTextEdit] = []
        /// What the text storage holds, lexed.
        let editorText: SQLEditorText
        private let highlighter: SQLHighlighter
        /// The string last seen to be what the text storage holds, while it still is.
        private var shownText: NSString?
        private lazy var completion = SQLCompletionController(host: self)
        private var observers: [any NSObjectProtocol] = []

        init(_ parent: SQLEditor) {
            self.parent = parent
            editorText = SQLEditorText(mode: parent.lexingMode)
            highlighter = SQLHighlighter(text: editorText)
            super.init()
        }

        static func baseAttributes(fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
            [.font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), .foregroundColor: NSColor.labelColor]
        }

        func observeScrolling(of scrollView: NSScrollView) {
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollView.contentView.postsFrameChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scrollView.contentView,
                                                                    queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.highlightVisibleRange() }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView,
                                                                    queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.ruler?.needsDisplay = true
                    self?.hideCompletions()
                    self?.highlightVisibleRange()
                }
            })
        }

        // MARK: Text changes

        /// Records every character edit (typing, paste, undo, input methods, multi-range edits as their
        /// union). `willProcessEditing` reports the exact range; after attribute fixing (`didProcessEditing`)
        /// it is widened to the end of the paragraph, which would drop markers later on the same line.
        nonisolated func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                                     range editedRange: NSRange, changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            // Described here, from the edited storage (scans only the inserted text); not describable →
            // invalidate everything rather than guess.
            let edit = SQLTextEdit.made(in: textStorage.mutableString, editedRange: editedRange, changeInLength: delta)
                ?? SQLTextEdit(range: 0..<Int.max, replacementLength: 0)
            MainActor.assumeIsolated {
                shownText = nil
                if let storage = textView?.textStorage {
                    let isFollowed = editorText.follow(edit, in: storage)
                    highlighter.follow(isFollowed ? edit : nil)
                }
                guard !isApplyingBinding else { return }
                pendingEdits.append(edit)
            }
        }

        /// Brings the view in line with the binding. Skipped while the text storage is ahead of it: an
        /// input method is composing (marked text fires `willProcessEditing` but no `textDidChange`) or
        /// edits wait to be reported. Replacing the text then would destroy the composition, and the
        /// binding's diagnostics describe older text.
        func update(from editor: SQLEditor) {
            let modeChanged = editor.lexingMode != parent.lexingMode
            parent = editor
            guard let textView, let storage = textView.textStorage else { return }
            if modeChanged { rehighlight() }
            if textView.isEditable != editor.isEditable { textView.isEditable = editor.isEditable }
            if textView.hasMarkedText() { return }
            if !pendingEdits.isEmpty {
                // Edits without a `textDidChange` (e.g. a cancelled composition): report them now, after
                // this view update, so the binding catches up instead of being overwritten.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.hasPendingEdits else { return }
                    self.reportPendingEdits()
                }
                return
            }
            let text = editor.text
            if !shows(text, in: storage) {
                hideCompletions()
                isApplyingBinding = true
                textView.string = text
                isApplyingBinding = false
                pendingEdits.removeAll()
                shownText = text as NSString
                // The model's diagnostics already describe the new text.
                diagnostics = editor.diagnostics
                textView.setSelectedRange(NSRange(location: min(editor.selection.location, storage.length), length: 0))
                textChanged()
            } else if diagnostics != editor.diagnostics {
                diagnostics = editor.diagnostics
                diagnosticsDidChange()
            }
            let selection = editor.selection
            if selection != textView.selectedRange(), NSMaxRange(selection) <= storage.length, !isTrackingSelection {
                textView.setSelectedRange(selection)
                textView.scrollRangeToVisible(selection)
            }
        }

        /// The object `text` is, which `text as NSString` yields for every later use of the same string. Not inlined: an
        /// optimised build takes bridging the text view's string to a String and back for nothing, and keeps the text
        /// view's own, changing string: then it is never the object the binding hands back.
        @inline(never)
        private static func object(of text: String) -> NSString { text as NSString }

        /// Whether the text view holds exactly `text`. Comparing costs the length of the text, so it is done once for a
        /// string: the one the editor wrote to the binding comes back with every update.
        private func shows(_ text: String, in storage: NSTextStorage) -> Bool {
            let text = text as NSString
            if text === shownText { return true }
            guard storage.length == text.length, storage.mutableString.isEqual(to: text as String) else { return false }
            shownText = text
            return true
        }

        var hasPendingEdits: Bool { !pendingEdits.isEmpty }

        func textDidChange(_ notification: Notification) {
            reportPendingEdits()
        }

        /// Moves the diagnostics, tells the model about the edits, then writes the text to the binding.
        func reportPendingEdits() {
            guard !isApplyingBinding, let textView, !textView.hasMarkedText() || pendingEdits.isEmpty else { return }
            let edits = pendingEdits
            pendingEdits.removeAll()
            if !edits.isEmpty, !diagnostics.isEmpty {
                let remaining = SQLDiagnosticTracker.apply(edits, to: diagnostics)
                // Underlines move with their text; those of diagnostics that are gone are to be removed, wherever they are.
                if remaining.count != diagnostics.count { highlighter.invalidate() }
                diagnostics = remaining
            }
            // Before the text: the model adjusts its diagnostics for exactly these edits.
            parent.onEdit?(edits)
            let text = textView.string
            shownText = Self.object(of: text)
            parent.text = text
            textChanged()
            completion.didEdit(edits)
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            completion.lastInserted = replacementString ?? ""
            return true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, !isApplyingBinding else { return }
            let range = textView.selectedRange()
            isTrackingSelection = true
            if parent.selection != range { parent.selection = range }
            isTrackingSelection = false
            updateStatementHighlight()
            // Typing moves the cursor too; that edit is followed in `completionDidEdit`. Any other move ends the completion.
            if pendingEdits.isEmpty { completion.selectionDidChange(to: range) }
        }

        func textChanged() {
            guard let storage = textView?.textStorage else { return }
            // Every edit is followed; a storage that was filled before it had its delegate is read.
            if editorText.lines.length != storage.length { return rehighlight() }
            ruler?.show(editorText.lines)
            highlightVisibleRange()
        }

        /// Reads the whole text (the session lexes it differently, or the editor has just been given it) and colours it.
        func rehighlight() {
            guard let storage = textView?.textStorage else { return }
            editorText.mode = parent.lexingMode
            editorText.read(storage)
            highlighter.follow(nil)
            textChanged()
        }

        /// Diagnostics changed but the text did not: re-apply underlines (no re-lexing) and redraw messages.
        func diagnosticsDidChange() {
            highlightVisibleRange(force: true)
        }

        /// Colours the visible characters (plus a margin). Called after edits and when scrolling.
        func highlightVisibleRange(force: Bool = false) {
            guard let textView else { return }
            if force { highlighter.invalidate() }
            highlighter.update(textView, diagnostics: diagnostics, statementAt: highlightedCursor)
        }

        private func updateStatementHighlight() {
            guard let textView else { return }
            highlighter.updateStatement(textView, at: highlightedCursor)
        }

        /// Where the statement to highlight is; `nil` when none is to be.
        private var highlightedCursor: Int? {
            parent.highlightsCurrentStatement ? textView?.selectedRange().location : nil
        }

        // MARK: Key handling

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if completion.handleCommand(selector) { return true }
            if selector == #selector(NSResponder.insertTab(_:)) {
                textView.insertText("    ", replacementRange: textView.selectedRange())
                return true
            }
            return false
        }

        // MARK: Completion

        var completionTextView: SQLTextView? { textView }
        var completionProvider: CompletionProvider? { parent.completionProvider }
        var acceptsCompletion: Bool { parent.isEditable }

        func completionAccepted(_ item: CompletionItem) { parent.onCompletionAccepted?(item) }

        func completionStatementRange(at cursor: Int) -> Range<Int>? {
            guard let length = textView?.textStorage?.length else { return nil }
            return editorText.statementRange(at: cursor, length: length)
        }

        /// The items the popup lists; `nil` while it is hidden.
        var visibleCompletions: [CompletionItem]? { completion.visibleItems }

        func didInsertPair(_ opener: String) { completion.didInsertPair(opener) }

        func forceCompletion() { completion.openExplicitly() }

        func hideCompletions() { completion.hide() }
    }
}

/// NSTextView with SQL conveniences: pairing, auto-indent, ⌘/ comment toggle, ⌃Space completion,
/// and diagnostic messages drawn after the end of their line.
final class SQLTextView: NSTextView {
    weak var coordinator: SQLEditor.Coordinator?
    var inlineDiagnostics: [SQLDiagnostic] = []

    /// Predictions are marked text: they would end a completion with every key.
    override var inlinePredictionType: NSTextInputTraitType {
        get { .no }
        set {}
    }

    /// What the user's keys, or an input method's commit, are doing to the text.
    enum Input {
        case typing, deletion
        /// Any other key command.
        case command
    }

    /// The input being handled; `nil` for every other change of the text (undo, a paste, find and replace, a formatter).
    private(set) var input: Input?
    weak var inputObserver: (any SQLTextInputObserver)?

    static func isDeletion(_ selector: Selector) -> Bool { NSStringFromSelector(selector).hasPrefix("delete") }

    /// Runs `change`, the whole effect of one input, and reports its end. An input that is part of another reports nothing.
    private func handle(_ input: Input, _ change: () -> Void) {
        guard self.input == nil else { return change() }
        self.input = input
        change()
        self.input = nil
        inputObserver?.textInputDidEnd(input)
    }

    override func doCommand(by selector: Selector) {
        handle(Self.isDeletion(selector) ? .deletion : .command) { super.doCommand(by: selector) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawInlineDiagnostics(in: dirtyRect)
    }

    /// The first message of every visible line that has one, in a tinted capsule after the line's
    /// last character, truncated; skipped when less than 80 pt remain.
    private func drawInlineDiagnostics(in dirtyRect: NSRect) {
        guard !inlineDiagnostics.isEmpty, let layoutManager, let textContainer else { return }
        let text = string as NSString
        let length = text.length
        guard length > 0 else { return }
        let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let visible = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        let font = NSFont.systemFont(ofSize: max(9, (self.font?.pointSize ?? 13) - 2))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        var drawnLines = Set<Int>()
        for diagnostic in inlineDiagnostics {
            let location = diagnostic.range.lowerBound
            guard location >= 0, location < length, NSLocationInRange(location, visible) || location == NSMaxRange(visible) else { continue }
            let lineRange = text.lineRange(for: NSRange(location: location, length: 0))
            guard drawnLines.insert(lineRange.location).inserted else { continue }
            var lineEnd = NSMaxRange(lineRange)
            while lineEnd > lineRange.location, [0x0A, 0x0D].contains(text.character(at: lineEnd - 1)) { lineEnd -= 1 }
            let anchor = max(lineRange.location, lineEnd - 1)
            guard anchor < length else { continue }
            let glyph = layoutManager.glyphIndexForCharacter(at: anchor)
            guard glyph < layoutManager.numberOfGlyphs else { continue }
            let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            let origin = textContainerOrigin
            let x = used.maxX + origin.x + 22
            let available = visibleRect.maxX - x - 10
            guard available >= 80 else { continue }
            let color: NSColor = diagnostic.severity == .error ? .systemRed : .systemOrange
            // Bounded: messages are measured on every draw.
            let message = String(diagnostic.message.prefix(300)).replacingOccurrences(of: "\n", with: " ")
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
            let size = (message as NSString).size(withAttributes: attributes)
            let width = min(ceil(size.width), available - 12)
            let height = ceil(size.height)
            let capsule = NSRect(x: x, y: fragment.minY + origin.y + max(0, (fragment.height - height - 2) / 2), width: width + 12, height: height + 2)
            guard capsule.intersects(dirtyRect) else { continue }
            color.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: capsule, xRadius: capsule.height / 2, yRadius: capsule.height / 2).fill()
            (message as NSString).draw(with: NSRect(x: x + 6, y: capsule.minY + 1, width: width, height: height),
                                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
        }
    }

    private static let pairs: [String: String] = ["(": ")", "'": "'", "\"": "\"", "`": "`"]
    private static let closers: Set<String> = [")", "'", "\"", "`"]

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .control, event.keyCode == 49 { // ⌃Space
            coordinator?.forceCompletion()
            return
        }
        if flags == .command, event.charactersIgnoringModifiers == "/" {
            toggleComment()
            return
        }
        super.keyDown(with: event)
    }

    /// Replaces `range` with `replacement` as a single undo step (⌘Z restores the original), then selects
    /// `selection`. Goes through `shouldChangeText` / `didChangeText` like typing, so edit tracking sees it.
    ///
    /// Refused (nothing changes, and the outcome says why) while an input method composes, which must never be
    /// interrupted, and when the live text is not exactly `source`, the text the edit was computed from. The comparison is by UTF-16 unit: Swift's `==` also
    /// equates canonically equivalent texts (`é` and `e` + U+0301), whose offsets differ.
    @discardableResult
    func replace(_ range: NSRange, of source: String, with replacement: String, actionName: String,
                 selecting selection: NSRange) -> SQLEditorController.ReplaceOutcome {
        guard isEditable else { return .readOnly }
        guard !hasMarkedText() else { return .composing }
        guard let textStorage, textStorage.mutableString.isEqual(to: source), Self.contains(range, length: textStorage.length) else {
            return .textChanged
        }
        guard replaceAsOneStep(range, with: replacement, actionName: actionName, selecting: selection) else { return .readOnly }
        return .replaced
    }

    /// Does what accepting a completion does, as an undo step of its own; `false` when the editor does not accept edits.
    func insertCompletion(_ edit: CompletionEdit) -> Bool {
        guard isEditable, !hasMarkedText(), let textStorage, Self.contains(edit.range, length: textStorage.length) else { return false }
        let caret = NSRange(location: edit.caret, length: 0)
        guard edit.replacesText(in: textStorage.mutableString) else {
            select(caret)
            return true
        }
        return replaceAsOneStep(edit.range, with: edit.replacement, actionName: "Completion", selecting: caret)
    }

    /// Not NSMaxRange: `location + length` overflows (and traps) for NSNotFound.
    private static func contains(_ range: NSRange, length: Int) -> Bool {
        range.location >= 0 && range.length >= 0 && range.location <= length && range.length <= length - range.location
    }

    /// Replaces `range` and selects `selection`. Undoing restores the selection there was, redoing this one: left to itself,
    /// the text view selects what it puts back, and the next key erases it.
    private func replaceAsOneStep(_ range: NSRange, with replacement: String, actionName: String, selecting selection: NSRange) -> Bool {
        let earlierSelection = selectedRange()
        breakUndoCoalescing()
        undoManager?.beginUndoGrouping()
        defer {
            undoManager?.endUndoGrouping()
            breakUndoCoalescing()
        }
        // A step's parts are undone last to first, and redone first to last: one on either side of the text's own.
        registerSelection(undoing: earlierSelection, redoing: nil)
        guard shouldChangeText(in: range, replacementString: replacement) else { return false }
        textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: typingAttributes))
        didChangeText()
        registerSelection(undoing: nil, redoing: selection)
        undoManager?.setActionName(actionName)
        select(selection)
        return true
    }

    /// A part of the undo step being made that selects `undone` when it is undone and `redone` when it is redone.
    ///
    /// The undo manager, the window's, outlives this view and does not retain what it calls: the step keeps its target
    /// alive, and that holds the view weakly.
    private func registerSelection(undoing undone: NSRange?, redoing redone: NSRange?) {
        let target = SelectionUndoTarget(view: self)
        undoManager?.registerUndo(withTarget: target) { [target] _ in
            MainActor.assumeIsolated {
                guard let view = target.view else { return }
                if let undone { view.select(undone) }
                view.registerSelection(undoing: redone, redoing: undone)
            }
        }
    }

    private final class SelectionUndoTarget {
        weak var view: SQLTextView?

        init(view: SQLTextView) { self.view = view }
    }

    /// Selects `range`, as far as the text has it, and scrolls there.
    private func select(_ range: NSRange) {
        let length = (string as NSString).length
        let location = max(0, min(range.location, length))
        let clamped = NSRange(location: location, length: max(0, min(range.length, length - location)))
        setSelectedRange(clamped)
        scrollRangeToVisible(clamped)
    }

    override func complete(_ sender: Any?) {
        coordinator?.forceCompletion()
    }

    override func resignFirstResponder() -> Bool {
        coordinator?.hideCompletions()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        coordinator?.hideCompletions()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidHide() {
        coordinator?.hideCompletions()
        super.viewDidHide()
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        handle(.typing) { insert(insertString, replacementRange: replacementRange) }
    }

    private func insert(_ insertString: Any, replacementRange: NSRange) {
        // What an input method commits replaces its marked text as it is.
        guard isEditable, !hasMarkedText(), let typed = insertString as? String, typed.count == 1 else {
            super.insertText(insertString, replacementRange: replacementRange)
            return
        }
        let selection = selectedRange()
        let text = string as NSString
        let next = selection.location < text.length ? text.substring(with: NSRange(location: selection.location, length: 1)) : ""
        if Self.closers.contains(typed), next == typed, selection.length == 0 {
            setSelectedRange(NSRange(location: selection.location + 1, length: 0))
            return
        }
        if let closer = Self.pairs[typed], selection.length == 0, shouldPair(typed, next: next, text: text, at: selection.location) {
            super.insertText(typed + closer, replacementRange: replacementRange)
            setSelectedRange(NSRange(location: selection.location + 1, length: 0))
            coordinator?.didInsertPair(typed)
            return
        }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    private func shouldPair(_ opener: String, next: String, text: NSString, at location: Int) -> Bool {
        let boundary = next.isEmpty || next.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || Self.closers.contains(next) || next == "," || next == ";"
        guard boundary else { return false }
        if opener != "(" {
            guard location > 0 else { return true }
            let previous = text.substring(with: NSRange(location: location - 1, length: 1))
            return previous.rangeOfCharacter(from: .alphanumerics) == nil
        }
        return true
    }

    override func deleteBackward(_ sender: Any?) {
        handle(.deletion) { deletePairOrCharacter(sender) }
    }

    private func deletePairOrCharacter(_ sender: Any?) {
        let selection = selectedRange()
        let text = string as NSString
        if selection.length == 0, selection.location > 0, selection.location < text.length {
            let previous = text.substring(with: NSRange(location: selection.location - 1, length: 1))
            let next = text.substring(with: NSRange(location: selection.location, length: 1))
            if Self.pairs[previous] == next {
                insertText("", replacementRange: NSRange(location: selection.location - 1, length: 2))
                return
            }
        }
        super.deleteBackward(sender)
    }

    override func insertNewline(_ sender: Any?) {
        let text = string as NSString
        let location = selectedRange().location
        let lineRange = text.lineRange(for: NSRange(location: location, length: 0))
        let line = text.substring(with: NSRange(location: lineRange.location, length: location - lineRange.location))
        let indentation = String(line.prefix { $0 == " " || $0 == "\t" })
        insertText("\n" + indentation, replacementRange: selectedRange())
    }

    /// Adds or removes `-- ` at the start of every selected line.
    func toggleComment() {
        let text = string as NSString
        let lines = text.lineRange(for: selectedRange())
        let block = text.substring(with: lines)
        var parts = block.components(separatedBy: "\n")
        let hasTrailingNewline = block.hasSuffix("\n")
        if hasTrailingNewline { parts.removeLast() }
        let nonEmpty = parts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allCommented = !nonEmpty.isEmpty && nonEmpty.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("--") }
        let updated = parts.map { line -> String in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
            if allCommented {
                guard let range = line.range(of: "--") else { return line }
                var result = line
                result.removeSubrange(range)
                if result[range.lowerBound...].hasPrefix(" ") { result.remove(at: range.lowerBound) }
                return result
            }
            let indent = line.prefix { $0 == " " || $0 == "\t" }
            return indent + "-- " + line.dropFirst(indent.count)
        }.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
        insertText(updated, replacementRange: lines)
        setSelectedRange(NSRange(location: lines.location, length: (updated as NSString).length))
    }
}

// MARK: - Line numbers

final class LineNumberRulerView: NSRulerView {
    private weak var textView: NSTextView?
    private var lineStarts: [Int] = [0]

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 38
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
    }

    /// The lines of the text, as they are now.
    func show(_ lines: SQLLineIndex) {
        lineStarts = lines.lineStarts
        let digits = max(2, String(lineStarts.count).count)
        let thickness = CGFloat(digits) * 7.5 + 18
        if abs(thickness - ruleThickness) > 0.5 { ruleThickness = thickness }
        needsDisplay = true
    }

    private func lineIndex(for location: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= location { low = mid } else { high = mid - 1 }
        }
        return low
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        NSColor.windowBackgroundColor.withAlphaComponent(0.4).setFill()
        bounds.fill()
        NSColor.separatorColor.withAlphaComponent(0.5).setFill()
        NSRect(x: bounds.maxX - 0.5, y: bounds.minY, width: 0.5, height: bounds.height).fill()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let currentLine = lineIndex(for: textView.selectedRange().location)
        let visible = textView.visibleRect
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let characterRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let length = textView.textStorage?.length ?? 0
        var line = lineIndex(for: characterRange.location)
        while line < lineStarts.count {
            let start = lineStarts[line]
            if start > NSMaxRange(characterRange), start > characterRange.location { break }
            var lineRect: NSRect
            if start >= length {
                lineRect = layoutManager.extraLineFragmentRect
                if lineRect.isEmpty, length > 0 { break }
            } else {
                let glyph = layoutManager.glyphIndexForCharacter(at: start)
                lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            }
            let y = convert(NSPoint(x: 0, y: lineRect.minY + textView.textContainerOrigin.y), from: textView).y
            var lineAttributes = attributes
            if line == currentLine { lineAttributes[.foregroundColor] = NSColor.secondaryLabelColor }
            let label = "\(line + 1)" as NSString
            let size = label.size(withAttributes: lineAttributes)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y + (lineRect.height - size.height) / 2), withAttributes: lineAttributes)
            line += 1
        }
    }
}

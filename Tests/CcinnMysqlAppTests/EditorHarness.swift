import AppKit
@testable import CcinnMysqlKit
import SwiftUI
import Testing
@testable import CcinnMysql

/// Waits for `condition`, for as long as a slow machine may take: other tests hold the main actor for seconds, so the
/// wait is over only after both a generous time and many looks. `false`: it never held.
@MainActor
func eventually(_ condition: @MainActor () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(60)
    var looks = 0
    while !condition() {
        looks += 1
        if looks > 200, ContinuousClock.now > deadline { return condition() }
        try await Task.sleep(for: .milliseconds(10))
    }
    return true
}

/// Holds work until the test lets it go on.
@MainActor
final class Gate {
    private(set) var isOpen: Bool
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(isOpen: Bool) { self.isOpen = isOpen }

    /// How many are held.
    var held: Int { waiting.count }

    func pass() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        let released = waiting
        waiting = []
        for continuation in released { continuation.resume() }
    }
}

/// How often the editor asked its completion provider.
@MainActor
final class CallCounter {
    var count = 0
    /// How many of those requests were answered.
    var answered = 0
    /// The text of every request.
    var texts: [String] = []
}

/// An editor wired like `SQLWorkbenchView` wires it, with the binding and the model's diagnostics held
/// here, so tests can play the model's part (including lagging behind the text view).
@MainActor
final class EditorHarness {
    var text: String
    var selection = NSRange(location: 0, length: 0)
    var diagnostics: [SQLDiagnostic] = []
    var reportedEdits: [SQLTextEdit] = []
    var acceptedCompletions: [CompletionItem] = []
    var completionProvider: CompletionProvider?
    var isEditable = true
    let completionRequests: CallCounter
    let textView: SQLTextView
    let coordinator: SQLEditor.Coordinator
    let window: NSWindow
    let scrollView: NSScrollView?

    /// `server` holds the answers of `completionSchema`, as one that takes its time does, until the test opens it.
    /// `scrolls` puts the editor into a scroll view of `height`, as the app does.
    init(_ text: String, diagnostics: [SQLDiagnostic] = [], completionSchema: SchemaSnapshot? = nil, server: Gate? = nil,
         completionProvider provider: CompletionProvider? = nil, scrolls: Bool = false, height: CGFloat = 400) {
        self.text = text
        self.diagnostics = diagnostics
        let requests = CallCounter()
        completionRequests = requests
        completionProvider = provider
        if let completionSchema {
            completionProvider = { request, deliver in
                requests.count += 1
                requests.texts.append(request.text)
                return Task {
                    await server?.pass()
                    deliver(CompletionEngine.complete(request, schema: completionSchema))
                    requests.answered += 1
                }
            }
        }
        let frame = NSRect(x: 0, y: 0, width: 800, height: height)
        textView = SQLTextView(frame: frame)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        scrollView = scrolls ? NSScrollView(frame: frame) : nil
        coordinator = SQLEditor.Coordinator(SQLEditor(text: .constant(text), selection: .constant(selection)))
        coordinator.parent = editor
        textView.coordinator = coordinator
        textView.delegate = coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.string = text
        textView.textStorage?.delegate = coordinator
        coordinator.textView = textView
        coordinator.diagnostics = diagnostics
        if let scrollView {
            textView.minSize = .zero
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isVerticallyResizable = true
            textView.autoresizingMask = [.width]
            scrollView.documentView = textView
            coordinator.observeScrolling(of: scrollView)
            window.contentView = scrollView
        } else {
            window.contentView = textView
        }
        window.makeFirstResponder(textView)
    }

    var editor: SQLEditor {
        SQLEditor(text: Binding(get: { self.text }, set: { self.text = $0 }),
                  selection: Binding(get: { self.selection }, set: { self.selection = $0 }),
                  isEditable: isEditable,
                  diagnostics: diagnostics,
                  completionProvider: completionProvider,
                  onCompletionAccepted: { self.acceptedCompletions.append($0) },
                  onEdit: { self.reportedEdits += $0 })
    }

    /// What SwiftUI does on every re-render of the workbench.
    func render() { coordinator.update(from: editor) }

    func type(_ string: String, at location: Int) {
        textView.setSelectedRange(NSRange(location: location, length: 0))
        selection = textView.selectedRange()
        textView.insertText(string, replacementRange: textView.selectedRange())
    }

    /// Types `string` at the end, one key at a time.
    func typeAtEnd(_ string: String) {
        for character in string { type(String(character), at: (textView.string as NSString).length) }
    }

    /// Types `string` at the caret, one key at a time.
    func typeAtCaret(_ string: String) {
        for character in string { textView.insertText(String(character), replacementRange: textView.selectedRange()) }
    }

    /// Puts the caret at `location`, as a click does.
    func placeCaret(_ location: Int) { textView.setSelectedRange(NSRange(location: location, length: 0)) }

    func placeCaretAtEnd() { placeCaret((textView.string as NSString).length) }

    func press(_ selector: Selector) { textView.doCommand(by: selector) }

    var caret: Int { textView.selectedRange().location }

    // MARK: Completion

    /// The editor's completion, which its text view reports to.
    var completion: SQLCompletionController? {
        _ = coordinator.visibleCompletions // created on first use
        return textView.inputObserver as? SQLCompletionController
    }

    /// The open list's panel.
    var panel: CompletionPanel? {
        window.childWindows?.lazy.compactMap { $0 as? CompletionPanel }.first { $0.isVisible }
    }

    var listedLabels: [String]? { coordinator.visibleCompletions?.map(\.label) }

    /// The label of the selected row of the open list; `nil` when none is.
    var selectedLabel: String? {
        guard let items = coordinator.visibleCompletions, let row = panel?.selectedRow, items.indices.contains(row) else { return nil }
        return items[row].label
    }

    /// Waits until the popup lists exactly `labels`.
    func waitForCompletions(_ labels: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let listed = try await eventually { self.listedLabels == labels }
        #expect(listed, "the popup lists \(listedLabels ?? []) instead", sourceLocation: sourceLocation)
    }

    /// Labels of the completion popup once it shows something, `nil` if it never does.
    func shownCompletions() async throws -> [String]? {
        _ = try await eventually { self.listedLabels != nil }
        return listedLabels
    }

    /// The labels listed once the provider has answered everything it was asked; what does not open then does not open.
    func completionsOnceAnswered(sourceLocation: SourceLocation = #_sourceLocation) async throws -> [String]? {
        let answered = try await eventually { self.completionRequests.answered == self.completionRequests.count }
        #expect(answered && completionRequests.count > 0, sourceLocation: sourceLocation)
        return listedLabels
    }
}

/// A completion provider that answers inside the key event with fixed items, or, `held`, when the test says so.
@MainActor
final class ScriptedProvider {
    var items: [CompletionItem]
    /// How the list opens, by the text before the name at the cursor.
    var autoOpen: (String) -> CompletionAutoOpen
    var isHeld = false
    private(set) var requests: [CompletionRequest] = []
    private var deliveries: [(request: CompletionRequest, deliver: @MainActor (CompletionResult) -> Void)] = []
    /// Called with every request, before it is answered.
    var onRequest: (() -> Void)?
    /// Set to hand a task back: what the provider still loads.
    var makeTask: (() -> Task<Void, Never>)?

    init(_ items: [CompletionItem] = [], autoOpen: @escaping (String) -> CompletionAutoOpen = { _ in .whenTyping }) {
        self.items = items
        self.autoOpen = autoOpen
    }

    var provider: CompletionProvider {
        { [self] request, deliver in
            onRequest?()
            requests.append(request)
            deliveries.append((request, deliver))
            if !isHeld { deliver(result(for: request)) }
            return makeTask?()
        }
    }

    var invocations: [Int] { requests.map(\.invocation) }

    /// Answers request `index` (again).
    func answer(_ index: Int) {
        guard deliveries.indices.contains(index) else { return }
        let delivery = deliveries[index]
        delivery.deliver(result(for: delivery.request))
    }

    func result(for request: CompletionRequest) -> CompletionResult {
        let text = request.text as NSString
        let start = CompletionResult.nameStart(in: text, before: request.cursor)
        let isQuoted = start < text.length && text.character(at: start) == 0x60
        return CompletionResult(replacementRange: start..<start, prefix: "", items: items,
                                autoOpen: autoOpen(text.substring(to: start)), isQuoted: isQuoted)
    }
}

/// A completion item, with only what a test is about.
func completionItem(_ label: String, _ kind: CompletionItem.Kind = .table, insert: String? = nil, detail: String? = nil,
                    documentation: String? = nil, caretOffset: Int? = nil, continues: Bool = false,
                    trailingSpace: Bool = false, matching: [Range<Int>] = []) -> CompletionItem {
    var item = CompletionItem(kind: kind, label: label, insertText: insert ?? label, detail: detail, documentation: documentation,
                              caretOffset: caretOffset, continues: continues, trailingSpace: trailingSpace)
    item.matchedRanges = matching
    return item
}

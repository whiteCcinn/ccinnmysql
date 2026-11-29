import AppKit
import CcinnMysqlKit
import SwiftUI

@MainActor
@Observable
final class CompletionListModel {
    var items: [CompletionItem] = []
    var prefix = ""
    var selectedIndex = 0
    var onAccept: (CompletionItem) -> Void = { _ in }

    static let rowHeight: CGFloat = 24
    static let visibleRows = 9

    /// The user moved the selection (arrow keys, a click) since the prefix last changed.
    private var selectionMoved = false

    /// Selects the best match, unless the user picked another item for this same prefix (and it is still listed),
    /// e.g. while the second answer, with schema loaded meanwhile, arrives.
    func update(items: [CompletionItem], prefix: String) {
        let kept = selectionMoved && prefix == self.prefix ? selectedItem?.id : nil
        if prefix != self.prefix { selectionMoved = false }
        self.items = items
        self.prefix = prefix
        selectedIndex = kept.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
    }

    /// Forgets the list and the user's selection: the next list starts at its best match.
    func reset() {
        items = []
        prefix = ""
        selectedIndex = 0
        selectionMoved = false
    }

    func select(_ index: Int) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
        selectionMoved = true
    }

    var selectedItem: CompletionItem? { items.indices.contains(selectedIndex) ? items[selectedIndex] : nil }

    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        selectedIndex = min(max(0, selectedIndex + delta), items.count - 1)
        selectionMoved = true
    }

    var preferredSize: NSSize {
        let rows = CGFloat(min(items.count, Self.visibleRows))
        let footer: CGFloat = selectedItem?.kind == .function ? 26 : 0
        return NSSize(width: 460, height: rows * Self.rowHeight + 10 + footer)
    }
}

final class CompletionPanel: NSPanel {
    init(model: CompletionListModel) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        hasShadow = true
        backgroundColor = .clear
        isOpaque = false
        hidesOnDeactivate = true
        becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: CompletionListView(model: model))
        host.autoresizingMask = [.width, .height]
        contentView = host
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct CompletionListView: View {
    @Bindable var model: CompletionListModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Rows keep the identity of their item. Keyed by position (`.id(index)`), row 0 stayed "the
                        // same view" across results and kept drawing the first list ever shown.
                        ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                            CompletionRow(item: item, prefix: model.prefix, isSelected: index == model.selectedIndex)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    model.select(index)
                                    model.onAccept(item)
                                }
                        }
                    }
                    .padding(5)
                }
                .scrollIndicators(.never)
                .onChange(of: model.selectedIndex) { _, _ in
                    if let item = model.selectedItem { proxy.scrollTo(item.id) }
                }
            }
            if let item = model.selectedItem, item.kind == .function, let detail = item.detail {
                Divider()
                Text(detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator.opacity(0.7), lineWidth: 0.5))
    }
}

private struct CompletionRow: View {
    let item: CompletionItem
    let prefix: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isSelected ? .white : color)
                .frame(width: 18)
            Text(item.label)
                .font(.system(size: 12.5, weight: item.kind == .keyword ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(isSelected ? .white : .primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let detail = item.detail, item.kind != .function {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: CompletionListModel.rowHeight)
        .background(isSelected ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    private var icon: String {
        switch item.kind {
        case .snippet: "text.badge.plus"
        case .value: "quote.opening"
        case .dataType: "number.square"
        case .column: "c.square"
        case .alias: "at"
        case .table: "tablecells"
        case .view: "eye"
        case .routine: "function"
        case .database: "cylinder"
        case .function: "function"
        case .keyword: "textformat"
        }
    }

    private var color: Color {
        switch item.kind {
        case .snippet: .orange
        case .value: Color(nsColor: .syntaxString)
        case .dataType: Color(nsColor: .syntaxKeyword)
        case .column: Color(nsColor: .kindTable)
        case .alias: .pink
        case .table: Color(nsColor: .kindTable)
        case .view: Color(nsColor: .kindView)
        case .routine: Color(nsColor: .kindRoutine)
        case .database: .teal
        case .function: Color(nsColor: .syntaxFunction)
        case .keyword: Color(nsColor: .syntaxKeyword)
        }
    }
}

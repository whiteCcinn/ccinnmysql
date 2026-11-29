import CcinnMysqlKit

/// The rows of the suggestion list and which one is selected.
struct CompletionList {
    private(set) var items: [CompletionItem] = []
    /// `nil` while nothing is selected: the list opened on its own, and Return is not for it.
    private(set) var selectedIndex: Int?
    private var prefix = ""
    /// The user moved the selection (arrow keys, a click) since the prefix last changed.
    private var selectionMoved = false

    enum InitialSelection {
        case first, none
    }

    var selectedItem: CompletionItem? {
        guard let selectedIndex, items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    /// Lists `items`, the matches for the letters `prefix`. The selection starts as `initial` says, unless the user picked
    /// an item for these same letters, or `keepingSelection` says the list is the same one, searched wider, and the item
    /// is still listed.
    mutating func update(items: [CompletionItem], prefix: String, selecting initial: InitialSelection, keepingSelection: Bool = false) {
        let kept = keepingSelection || (selectionMoved && prefix == self.prefix) ? selectedItem : nil
        if prefix != self.prefix { selectionMoved = false }
        self.items = items
        self.prefix = prefix
        let first: Int? = initial == .first && !items.isEmpty ? 0 : nil
        selectedIndex = kept.flatMap(index(of:)) ?? first
    }

    /// Forgets the rows and the user's selection: the next list starts anew.
    mutating func reset() { self = CompletionList() }

    mutating func select(_ index: Int) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
        selectionMoved = true
    }

    /// Moves the selection; one step past an end wraps around, a page stops there. With nothing selected, the list is
    /// entered at the end the move comes from.
    mutating func moveSelection(by delta: Int, wrapping: Bool) {
        guard let last = items.indices.last, delta != 0 else { return }
        guard let selectedIndex else { return select(delta > 0 ? 0 : last) }
        let (moved, overflowed) = selectedIndex.addingReportingOverflow(delta)
        let target = overflowed ? (delta > 0 ? Int.max : Int.min) : moved
        if items.indices.contains(target) { return select(target) }
        if wrapping { return select(delta > 0 ? 0 : last) }
        select(delta > 0 ? last : 0)
    }

    /// Where `item` is listed now: the same one, else the one of its kind and name (a wider search may tell more about it).
    private func index(of item: CompletionItem) -> Int? {
        items.firstIndex { $0.id == item.id } ?? items.firstIndex { $0.kind == item.kind && $0.label == item.label }
    }
}

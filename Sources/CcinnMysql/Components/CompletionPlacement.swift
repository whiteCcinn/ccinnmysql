import Foundation

/// Where the list goes: below the name's line, above it when there is no room. The side is chosen when the list opens and
/// kept while its name is typed, and the width only grows meanwhile. The height fits the rows: below the line the top
/// edge stays where it is, above the line the bottom edge, and the rows that find no room on their side scroll.
struct CompletionPlacement {
    /// Between the line and the list.
    static let gap: CGFloat = 3
    /// From the list's left edge to its labels: they line up with the typed name.
    static let labelInset: CGFloat = 38
    /// One row, on a screen that has no room for it.
    private static let minimumHeight: CGFloat = 34

    private enum Side {
        case below, above
    }

    private var side: Side?
    private var width: CGFloat = 0

    /// The list has been placed for this name.
    var isChosen: Bool { side != nil }

    /// The list's frame for content of `wanted` size at `anchor` (the start of the name, in screen coordinates) within
    /// `screen`; `nil` when `anchor` is no place on a screen.
    mutating func frame(for wanted: NSSize, at anchor: NSRect, in screen: NSRect) -> NSRect? {
        let edges = [anchor.minX, anchor.minY, anchor.maxY, wanted.width, wanted.height]
        guard !anchor.isNull, edges.allSatisfy(\.isFinite), screen.width > 0, screen.height > 0 else { return nil }
        width = max(width, wanted.width)
        let roomBelow = anchor.minY - Self.gap - screen.minY
        let roomAbove = screen.maxY - anchor.maxY - Self.gap
        let side = self.side ?? (roomBelow >= wanted.height || roomBelow >= roomAbove ? .below : .above)
        self.side = side
        let room = max(side == .below ? roomBelow : roomAbove, Self.minimumHeight)
        let height = min(wanted.height, room, screen.height)
        let width = min(self.width, screen.width)
        let y = side == .below ? anchor.minY - Self.gap - height : anchor.maxY + Self.gap
        return NSRect(x: min(max(screen.minX, anchor.minX - Self.labelInset), screen.maxX - width),
                      y: min(max(screen.minY, y), screen.maxY - height), width: width, height: height)
    }
}

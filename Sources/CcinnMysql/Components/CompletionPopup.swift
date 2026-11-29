import AppKit
import CcinnMysqlKit

/// The window of the suggestion list. It floats over the editor and never takes the keyboard from it: the editor handles
/// the keys, the list only shows them.
final class CompletionPanel: NSPanel {
    static let minimumWidth: CGFloat = 320
    static let maximumWidth: CGFloat = 640
    static let rowHeight: CGFloat = 24
    static let visibleRows = 9

    /// A click: a press and a release on the row of the same item.
    var onAccept: @MainActor (_ item: CompletionItem) -> Void = { _ in }
    /// A press on a row: it is selected, and accepted once the button is released on it.
    var onSelect: @MainActor (_ row: Int) -> Void = { _ in }

    /// Replaces what says the selected item to VoiceOver.
    var announce: (@MainActor (String) -> Void)? {
        get { listView.announce }
        set { listView.announce = newValue }
    }

    private let listView = CompletionListView()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.minimumWidth, height: 200), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        hasShadow = true
        backgroundColor = .clear
        isOpaque = false
        hidesOnDeactivate = true
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        contentView = listView
        listView.onPress = { [weak self] row in self?.onSelect(row) }
        listView.onClick = { [weak self] item in self?.onAccept(item) }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Lays the list out once with a row of every kind: fonts, icons and views are ready when the first list opens.
    func prepare() {
        var list = CompletionList()
        list.update(items: CompletionKindStyle.allKinds.map { CompletionItem(kind: $0, label: "a", insertText: "a", detail: "a", documentation: "a") },
                    prefix: "", selecting: .first)
        listView.show(list, startingOver: true)
        setContentSize(fittingContentSize)
        listView.layoutSubtreeIfNeeded()
        listView.reset()
    }

    /// The size the rows ask for; the list scrolls when it gets less.
    var fittingContentSize: NSSize { listView.fittingContentSize }

    /// The selected row; `nil` when none is.
    var selectedRow: Int? { listView.selectedRow }

    /// `startingOver`: the rows are another name's, and nothing is kept of the list shown before.
    func show(_ list: CompletionList, startingOver: Bool = false) { listView.show(list, startingOver: startingOver) }

    func select(_ row: Int?) {
        listView.select(row)
        listView.announceSelection()
    }

    /// Opens over `textView` (or moves, when it is open already), in its window and with its appearance.
    func open(over textView: NSTextView, frame: NSRect) {
        guard let window = textView.window else { return }
        appearanceSource = textView
        if self.frame != frame {
            setFrame(frame, display: false)
            invalidateShadow()
        }
        if parent !== window {
            parent?.removeChildWindow(self)
            window.addChildWindow(self, ordered: .above)
        }
        if !isVisible { orderFront(nil) }
        listView.announceSelection()
    }

    func dismiss() {
        parent?.removeChildWindow(self)
        orderOut(nil)
        listView.reset()
    }
}

/// The rows, and under them what is known about the selected one.
private final class CompletionListView: NSVisualEffectView, NSTableViewDataSource, NSTableViewDelegate {
    var onPress: @MainActor (Int) -> Void = { _ in }
    var onClick: @MainActor (CompletionItem) -> Void = { _ in }

    var announce: (@MainActor (String) -> Void)?

    private static let padding: CGFloat = 5
    private static let footerHeight: CGFloat = 26

    private let table = CompletionTableView()
    private let scrollView = NSScrollView()
    private let footer = NSTextField(labelWithString: "")
    private let footerLine = NSBox()
    private var items: [CompletionItem] = []
    private var selection: Int?
    /// What the mouse went down on, until it is released, the list changes or closes.
    private var pressedItem: CompletionItem?
    /// What VoiceOver heard last of this list.
    private var announcedItem: CompletionItem.ID?
    /// The list has had something to say about an item since it opened; the footer then stays, so nothing jumps.
    private var hasFooter = false
    private var widths = CompletionTextWidths()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: CompletionPanel.minimumWidth, height: 200))
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowHeight = CompletionPanel.rowHeight
        table.intercellSpacing = .zero
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.refusesFirstResponder = true
        table.allowsTypeSelect = false
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("SQL suggestions")
        table.onPress = { [weak self] row in self?.press(row) }
        table.onRelease = { [weak self] row in self?.release(row) }

        scrollView.documentView = table
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false
        addSubview(scrollView)

        footerLine.boxType = .separator
        footer.lineBreakMode = .byTruncatingTail
        footer.maximumNumberOfLines = 1
        footer.textColor = .secondaryLabelColor
        footer.cell?.truncatesLastVisibleLine = true
        addSubview(footerLine)
        addSubview(footer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        super.updateLayer()
        layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    var selectedRow: Int? { selection }

    var fittingContentSize: NSSize {
        let rows = CGFloat(min(max(1, items.count), CompletionPanel.visibleRows))
        var width = CompletionPanel.minimumWidth
        for item in items where width < CompletionPanel.maximumWidth {
            width = max(width, CompletionCellView.width(of: item, measuring: &widths) + 2 * Self.padding)
        }
        return NSSize(width: min(ceil(width), CompletionPanel.maximumWidth),
                      height: rows * CompletionPanel.rowHeight + 2 * Self.padding + (hasFooter ? Self.footerHeight : 0))
    }

    func show(_ list: CompletionList, startingOver: Bool) {
        if startingOver { announcedItem = nil }
        if startingOver || items != list.items { pressedItem = nil }
        items = list.items
        if startingOver { hasFooter = false }
        if !hasFooter { hasFooter = items.contains { CompletionFooter($0) != nil } }
        needsLayout = true
        updateRows()
        select(list.selectedIndex)
        if list.selectedIndex == nil, !items.isEmpty { table.scrollRowToVisible(0) }
    }

    /// Writes the items into the rows on screen, which costs half of what reloading the table does; rows that come into
    /// view later ask for theirs.
    private func updateRows() {
        if table.numberOfRows != items.count { table.noteNumberOfRowsChanged() }
        table.enumerateAvailableRowViews { rowView, row in
            guard items.indices.contains(row), let cell = rowView.view(atColumn: 0) as? CompletionCellView else { return }
            cell.show(items[row], isSelected: rowView.isSelected)
        }
    }

    func select(_ row: Int?) {
        let valid = row.flatMap { items.indices.contains($0) ? $0 : nil }
        selection = valid
        if let valid {
            table.selectRowIndexes(IndexSet(integer: valid), byExtendingSelection: false)
            layoutSubtreeIfNeeded()
            table.scrollRowToVisible(valid)
        } else {
            table.deselectAll(nil)
        }
        updateFooter()
    }

    func reset() {
        items = []
        selection = nil
        pressedItem = nil
        announcedItem = nil
        hasFooter = false
        table.reloadData()
    }

    override func layout() {
        super.layout()
        let footerHeight = hasFooter ? Self.footerHeight : 0
        let inside = bounds.insetBy(dx: Self.padding, dy: Self.padding)
        let rows = NSRect(x: inside.minX, y: inside.minY + footerHeight, width: max(0, inside.width), height: max(0, inside.height - footerHeight))
        if scrollView.frame != rows {
            scrollView.frame = rows
            table.sizeLastColumnToFit()
            if let selection { table.scrollRowToVisible(selection) }
        }
        footer.isHidden = !hasFooter
        footerLine.isHidden = !hasFooter
        footerLine.frame = NSRect(x: 0, y: footerHeight, width: bounds.width, height: 1)
        let textHeight = ceil(footer.intrinsicContentSize.height)
        footer.frame = NSRect(x: 10, y: (footerHeight - textHeight) / 2, width: max(0, bounds.width - 20), height: textHeight)
    }

    private func press(_ row: Int) {
        guard items.indices.contains(row) else { return }
        pressedItem = items[row]
        onPress(row)
    }

    /// By item, not by row: an answer during the press may have put another one there.
    private func release(_ row: Int?) {
        let pressed = pressedItem
        pressedItem = nil
        guard let pressed, let row, items.indices.contains(row), items[row] == pressed else { return }
        onClick(pressed)
    }

    private var selectedItem: CompletionItem? { selection.flatMap { items.indices.contains($0) ? items[$0] : nil } }

    private func updateFooter() {
        guard hasFooter else { return }
        let content = selectedItem.flatMap(CompletionFooter.init)
        footer.stringValue = content?.text ?? ""
        footer.font = content?.isCode == true ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 11)
        needsLayout = true
    }

    /// Says the selected item, unless it was said already, once the list is open. The keyboard stays in the editor, so
    /// VoiceOver does not follow the list on its own.
    func announceSelection() {
        guard let selectedItem, let parent = window?.parent, selectedItem.id != announcedItem else { return }
        announcedItem = selectedItem.id
        if let announce { return announce(CompletionCellView.spokenDescription(of: selectedItem)) }
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: parent, notification: .announcementRequested,
                             userInfo: [.announcement: CompletionCellView.spokenDescription(of: selectedItem),
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.makeView(withIdentifier: CompletionRowView.reuseIdentifier, owner: nil) as? CompletionRowView ?? CompletionRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let identifier = CompletionCellView.reuseIdentifier
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? CompletionCellView ?? CompletionCellView()
        cell.show(items[row], isSelected: row == selection)
        return cell
    }
}

/// What the list says about the selected item.
private struct CompletionFooter {
    let text: String
    /// Shown in the code font: a function's signature.
    let isCode: Bool

    private static let longestText = 400

    init?(_ item: CompletionItem) {
        let isCall = item.kind == .function
        let parts = [isCall ? item.detail : nil, item.documentation].compactMap { $0 }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        let joined = String(parts.joined(separator: "  ").prefix(Self.longestText))
        text = joined.components(separatedBy: .newlines).joined(separator: " ")
        isCode = isCall && item.detail?.isEmpty == false
    }
}

/// Text widths in the list's fonts, measured once per text: the same types and table names come back with every key.
@MainActor
private struct CompletionTextWidths {
    private var details: [String: CGFloat] = [:]
    private static let limit = 4_096
    private static let labelAdvance = ("0" as NSString).size(withAttributes: [.font: CompletionCellView.labelFont]).width

    /// Every ASCII character of the code font is as wide as the next, in every weight.
    func label(_ text: String) -> CGFloat {
        let units = text.utf8.count
        if units == text.utf16.count { return CGFloat(units) * Self.labelAdvance }
        return (text as NSString).size(withAttributes: [.font: CompletionCellView.boldLabelFont]).width
    }

    mutating func detail(_ text: String) -> CGFloat {
        if let known = details[text] { return known }
        if details.count >= Self.limit { details.removeAll(keepingCapacity: true) }
        let width = (text as NSString).size(withAttributes: [.font: CompletionCellView.detailFont]).width
        details[text] = width
        return width
    }
}

/// Every event in the list is the table's: rows have nothing to click of their own. It takes the first click (its window
/// never is key) and never the keyboard.
private final class CompletionTableView: NSTableView {
    var onPress: @MainActor (Int) -> Void = { _ in }
    /// Released on a row, or on none.
    var onRelease: @MainActor (Int?) -> Void = { _ in }

    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func mouseDown(with event: NSEvent) {
        if let row = row(under: event) { onPress(row) }
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) { onRelease(row(under: event)) }

    override func rightMouseDown(with event: NSEvent) {}

    private func row(under event: NSEvent) -> Int? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        return row >= 0 ? row : nil
    }
}

private final class CompletionRowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("completionRow")

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseIdentifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The selection looks the same although the list's window is never key.
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    /// The rows colour themselves; by default AppKit turns icons on a selection white.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override var isSelected: Bool {
        didSet {
            for case let cell as CompletionCellView in subviews { cell.isSelected = isSelected }
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        CompletionColors.selectedGround.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

/// The selected row's colours. In dark mode the accent colour is light, so the text on it is dark.
enum CompletionColors {
    static let selectedGround = NSColor.appAccent
    static let selectedText = NSColor.adaptive(light: .white, dark: .hex(0x06272D))
    static let selectedDetail = NSColor.adaptive(light: .white.withAlphaComponent(0.85), dark: .hex(0x06272D).withAlphaComponent(0.85))
}

/// How a kind of item is shown.
struct CompletionKindStyle {
    static let allKinds: [CompletionItem.Kind] = [.snippet, .column, .alias, .table, .view, .routine, .database, .function, .value, .dataType, .keyword]

    let symbolName: String
    let color: NSColor
    /// What VoiceOver calls it.
    let name: String

    init(_ kind: CompletionItem.Kind) {
        switch kind {
        case .snippet: (symbolName, color, name) = ("text.badge.plus", .systemOrange, "snippet")
        case .value: (symbolName, color, name) = ("quote.opening", .syntaxString, "value")
        case .dataType: (symbolName, color, name) = ("number.square", .syntaxKeyword, "data type")
        case .column: (symbolName, color, name) = ("c.square", .kindTable, "column")
        case .alias: (symbolName, color, name) = ("at", .systemPink, "alias")
        case .table: (symbolName, color, name) = ("tablecells", .kindTable, "table")
        case .view: (symbolName, color, name) = ("eye", .kindView, "view")
        case .routine: (symbolName, color, name) = ("function", .kindRoutine, "routine")
        case .database: (symbolName, color, name) = ("cylinder", .systemTeal, "database")
        case .function: (symbolName, color, name) = ("function", .syntaxFunction, "function")
        case .keyword: (symbolName, color, name) = ("textformat", .syntaxKeyword, "keyword")
        }
    }
}

/// One row: icon, name with the matched letters emphasised, detail. The texts are drawn, not laid out as views: a
/// key redraws up to nine rows.
private final class CompletionCellView: NSView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("completion")
    static let labelFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let keywordFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
    static let boldLabelFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold)
    static let detailFont = NSFont.systemFont(ofSize: 11)

    private static let inset: CGFloat = 7
    private static let iconWidth: CGFloat = 18
    private static let spacing: CGFloat = 8
    private static let smallestDetail: CGFloat = 40
    private static let labelX = inset + iconWidth + spacing

    private let icon = NSImageView()
    private var item: CompletionItem?

    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            updateIconColor()
            needsDisplay = true
        }
    }

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseIdentifier
        icon.imageScaling = .scaleNone
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        icon.setAccessibilityElement(false)
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    func show(_ item: CompletionItem, isSelected: Bool) {
        self.item = item
        self.isSelected = isSelected
        icon.image = CompletionIcons.image(for: item.kind)
        updateIconColor()
        setAccessibilityLabel(Self.spokenDescription(of: item))
        needsDisplay = true
    }

    static func spokenDescription(of item: CompletionItem) -> String {
        [item.label, CompletionKindStyle(item.kind).name, item.detail ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// The row width that shows `item` in full.
    static func width(of item: CompletionItem, measuring widths: inout CompletionTextWidths) -> CGFloat {
        let label = widths.label(item.label)
        let detail = shownDetail(of: item).map { widths.detail($0) + 2 * spacing } ?? 0
        return labelX + label + detail + inset
    }

    /// A function's signature is shown in full under the list instead.
    private static func shownDetail(of item: CompletionItem) -> String? {
        guard item.kind != .function, let detail = item.detail, !detail.isEmpty else { return nil }
        return detail
    }

    private func updateIconColor() {
        guard let item else { return }
        icon.contentTintColor = isSelected ? CompletionColors.selectedText : CompletionKindStyle(item.kind).color
    }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: Self.inset, y: 0, width: Self.iconWidth, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        let available = max(0, bounds.width - Self.labelX - Self.inset)
        let label = attributedLabel(of: item)
        let labelSize = label.size()
        let labelWidth = min(ceil(labelSize.width), available)
        draw(label, height: labelSize.height, in: NSRect(x: Self.labelX, y: 0, width: labelWidth, height: bounds.height))
        guard let detail = Self.shownDetail(of: item) else { return }
        let room = available - labelWidth - 2 * Self.spacing
        guard room >= Self.smallestDetail else { return }
        let text = NSAttributedString(string: detail, attributes: [
            .font: Self.detailFont, .foregroundColor: isSelected ? CompletionColors.selectedDetail : NSColor.secondaryLabelColor,
            .paragraphStyle: Self.detailParagraph,
        ])
        draw(text, height: text.size().height, in: NSRect(x: bounds.width - Self.inset - room, y: 0, width: room, height: bounds.height))
    }

    /// One line, vertically centred in `rect`, truncated as its paragraph style says.
    private func draw(_ text: NSAttributedString, height: CGFloat, in rect: NSRect) {
        let lineHeight = ceil(height)
        text.draw(in: NSRect(x: rect.minX, y: rect.minY + ((rect.height - lineHeight) / 2).rounded(), width: rect.width, height: lineHeight))
    }

    private func attributedLabel(of item: CompletionItem) -> NSAttributedString {
        let font = item.kind == .keyword ? Self.keywordFont : Self.labelFont
        let color = isSelected ? CompletionColors.selectedText : NSColor.labelColor
        let text = NSMutableAttributedString(string: item.label, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: Self.labelParagraph])
        let whole = 0..<text.length
        let matched: [NSAttributedString.Key: Any] = [.font: Self.boldLabelFont, .foregroundColor: isSelected ? CompletionColors.selectedText : NSColor.appAccent]
        for range in item.matchedRanges {
            let letters = range.clamped(to: whole)
            guard !letters.isEmpty else { continue }
            text.addAttributes(matched, range: NSRange(location: letters.lowerBound, length: letters.count))
        }
        return text
    }

    private static let labelParagraph = paragraph(.byTruncatingTail, .left)
    private static let detailParagraph = paragraph(.byTruncatingMiddle, .right)

    private static func paragraph(_ lineBreakMode: NSLineBreakMode, _ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = lineBreakMode
        style.alignment = alignment
        return style
    }
}

/// The icon of each kind, looked up once.
@MainActor
private enum CompletionIcons {
    private static var images: [CompletionItem.Kind: NSImage] = [:]

    static func image(for kind: CompletionItem.Kind) -> NSImage? {
        if let known = images[kind] { return known }
        let image = NSImage(systemSymbolName: CompletionKindStyle(kind).symbolName, accessibilityDescription: nil)
        images[kind] = image
        return image
    }
}

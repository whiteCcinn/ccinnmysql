import AppKit
import CcinnMysqlKit

/// The colours of an editor: tokens, diagnostics' underlines, and the background of the statement at the cursor. They are
/// temporary attributes of the layout manager, so they never invalidate the layout, and move with the text.
///
/// Only a window around the visible text is coloured. After an edit, just the part of it that reads differently is.
@MainActor
final class SQLHighlighter {
    /// What is coloured beyond the visible text, on both sides.
    private static let margin = 4_000

    private let text: SQLEditorText
    /// The coloured part of the text.
    private var window = 0..<0
    /// The part of it that edits have changed since.
    private var stale: Range<Int>?
    /// The part of the text with the statement's background.
    private var background: Range<Int>?

    init(text: SQLEditorText) {
        self.text = text
    }

    /// Follows an edit, which `text` has followed already (`nil`: it was read anew).
    func follow(_ edit: SQLTextEdit?) {
        guard let edit, let changed = text.document?.lastRead else {
            window = 0..<0
            stale = nil
            background = background.map { _ in 0..<Int.max }
            return
        }
        window = edit.follow(window)
        background = background.map(edit.follow)
        stale = stale.map(edit.follow).map { (earlier: Range<Int>) -> Range<Int> in earlier.union(changed) } ?? changed
    }

    /// Everything is to be coloured again.
    func invalidate() {
        window = 0..<0
        stale = nil
    }

    /// Colours the visible text as far as it is not coloured yet, or has changed.
    func update(_ textView: NSTextView, diagnostics: [SQLDiagnostic], statementAt cursor: Int?) {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer,
              let length = textView.textStorage?.length else { return }
        let glyphs = layoutManager.glyphRange(forBoundingRect: textView.visibleRect, in: container)
        let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let lower = min(max(0, visible.location), length)
        let upper = min(max(lower, NSMaxRange(visible)), length)
        let target = max(0, lower - Self.margin)..<min(length, upper + Self.margin)
        window = window.clamped(to: target)
        let changed: Range<Int>
        if window.lowerBound <= lower, upper <= window.upperBound, !window.isEmpty || target.isEmpty {
            changed = stale?.clamped(to: window) ?? 0..<0
        } else {
            window = target
            changed = target
        }
        stale = nil
        colour(changed, in: layoutManager, diagnostics)
        paintStatement(at: cursor, in: layoutManager, length: length, changed: changed)
    }

    /// The cursor moved, and nothing else.
    func updateStatement(_ textView: NSTextView, at cursor: Int?) {
        guard let layoutManager = textView.layoutManager, let length = textView.textStorage?.length else { return }
        paintStatement(at: cursor, in: layoutManager, length: length, changed: 0..<0)
    }

    // MARK: Colours

    private func colour(_ range: Range<Int>, in layoutManager: NSLayoutManager, _ diagnostics: [SQLDiagnostic]) {
        guard !range.isEmpty else { return }
        for key in [NSAttributedString.Key.foregroundColor, .underlineStyle, .underlineColor] {
            layoutManager.removeTemporaryAttribute(key, forCharacterRange: range.nsRange)
        }
        text.forEachToken(in: range) { (token: SQLToken, isFunction: Bool) -> Void in
            guard let color = Self.color(of: token.kind, isFunction: isFunction) else { return }
            layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: token.range.clamped(to: range).nsRange)
        }
        for diagnostic in diagnostics {
            // Exactly the marked text, as far as it is coloured now.
            let marked = diagnostic.range.clamped(to: range)
            guard !marked.isEmpty else { continue }
            let color: NSColor = diagnostic.severity == .error ? .systemRed : .systemOrange
            let style = NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue
            layoutManager.addTemporaryAttributes([.underlineStyle: style, .underlineColor: color], forCharacterRange: marked.nsRange)
        }
    }

    private static func color(of kind: SQLToken.Kind, isFunction: Bool) -> NSColor? {
        switch kind {
        case .keyword: .syntaxKeyword
        case .identifier: isFunction ? .syntaxFunction : nil
        case .quotedIdentifier: .syntaxQuoted
        case .string: .syntaxString
        case .number: .syntaxNumber
        case .comment: .syntaxComment
        case .executableComment, .variable: .syntaxVariable
        case .operator, .punctuation: .secondaryLabelColor
        }
    }

    /// The background of the statement at `cursor`, within the coloured window; what is painted elsewhere goes. Text that
    /// is new in the part `changed` has no background yet.
    private func paintStatement(at cursor: Int?, in layoutManager: NSLayoutManager, length: Int, changed: Range<Int>) {
        let whole = 0..<length
        let target = cursor.flatMap { text.statement(at: $0) }?.clamped(to: whole).clamped(to: window)
        let wanted = target.flatMap { $0.isEmpty ? nil : $0 }
        guard wanted != background else {
            if let added = wanted?.clamped(to: changed), !added.isEmpty {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.currentStatement, forCharacterRange: added.nsRange)
            }
            return
        }
        if let painted = background?.clamped(to: whole), !painted.isEmpty {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: painted.nsRange)
        }
        if let wanted {
            layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.currentStatement, forCharacterRange: wanted.nsRange)
        }
        background = wanted
    }
}

private extension SQLTextEdit {
    /// Where a range of the text before this edit is after it. What the edit replaces belongs to it.
    func follow(_ range: Range<Int>) -> Range<Int> {
        let end = self.range.lowerBound + replacementLength
        let delta = replacementLength - self.range.count
        let lower: Int
        if range.lowerBound <= self.range.lowerBound {
            lower = range.lowerBound
        } else {
            lower = range.lowerBound >= self.range.upperBound ? range.lowerBound + delta : self.range.lowerBound
        }
        let upper: Int
        if range.upperBound < self.range.lowerBound {
            upper = range.upperBound
        } else {
            upper = range.upperBound >= self.range.upperBound ? range.upperBound + delta : end
        }
        return lower..<max(lower, upper)
    }
}

private extension Range<Int> {
    var nsRange: NSRange { NSRange(location: lowerBound, length: count) }

    func union(_ other: Range<Int>) -> Range<Int> {
        Swift.min(lowerBound, other.lowerBound)..<Swift.max(upperBound, other.upperBound)
    }
}

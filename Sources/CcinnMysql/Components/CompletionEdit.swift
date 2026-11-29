import CcinnMysqlKit
import Foundation

/// What accepting an item does to the text: one replacement and where the caret goes.
struct CompletionEdit: Equatable {
    let range: NSRange
    let replacement: String
    /// UTF-16 offset in the text after the replacement.
    let caret: Int

    /// `nil` when `name`, the range the item replaces, is not in `text`.
    init?(accepting item: CompletionItem, replacing name: Range<Int>, in text: NSString) {
        guard name.lowerBound >= 0, name.upperBound <= text.length else { return nil }
        let following = text.length > name.upperBound ? text.character(at: name.upperBound) : nil
        let inserted = Inserted(item, following: following)
        let length = (inserted.text as NSString).length
        var replacement = inserted.text
        var caret = min(max(0, inserted.caret ?? length), length)
        if inserted.entersFollowingParentheses {
            caret += inserted.closesAtOnce && Self.startsCall(text, at: name.upperBound) ? 2 : 1
        } else if item.trailingSpace {
            if let following, Self.isBlank(following) {
                if inserted.caret == nil { caret += 1 }
            } else {
                // Before a line end too: what comes next is typed on this line.
                replacement += " "
                if inserted.caret == nil { caret += 1 }
            }
        }
        range = NSRange(location: name.lowerBound, length: name.count)
        self.replacement = replacement
        self.caret = name.lowerBound + caret
    }

    /// Whether the edit changes `text`, or moves the caret from `caret`.
    func changes(_ text: NSString, caret: Int) -> Bool { replacesText(in: text) || self.caret != caret }

    func replacesText(in text: NSString) -> Bool {
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= text.length else { return false }
        // By UTF-16 unit: Swift's `==` also equates canonically equivalent names.
        return !(text.substring(with: range) as NSString).isEqual(to: replacement)
    }

    private static func isBlank(_ unit: unichar) -> Bool { unit == 0x20 || unit == 0x09 }

    private static func startsCall(_ text: NSString, at index: Int) -> Bool {
        index + 1 < text.length && text.character(at: index) == openParenthesis && text.character(at: index + 1) == 0x29
    }

    private static let openParenthesis: unichar = 0x28

    /// An item's text as it goes in: a function's parentheses are closed, and not written again before existing ones.
    private struct Inserted {
        var text: String
        /// `nil`: at the end.
        var caret: Int?
        /// The text's own parentheses are left out; the caret goes into (or past) those that follow.
        var entersFollowingParentheses = false
        /// The function takes nothing: the caret goes past its parentheses.
        var closesAtOnce = false

        init(_ item: CompletionItem, following: unichar?) {
            text = item.insertText
            caret = item.caretOffset
            if text.hasSuffix("("), caret == nil {
                // Items of engines before `caretOffset`.
                caret = (text as NSString).length
                text += ")"
            }
            guard following == CompletionEdit.openParenthesis, text.hasSuffix("()") else { return }
            let name = String(text.dropLast(2))
            let nameLength = (name as NSString).length
            guard caret == nil || caret == nameLength + 1 else { return }
            closesAtOnce = caret == nil
            text = name
            caret = nil
            entersFollowingParentheses = true
        }
    }
}

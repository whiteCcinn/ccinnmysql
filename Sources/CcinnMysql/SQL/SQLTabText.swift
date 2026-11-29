import CcinnMysqlKit
import Foundation
import Observation

/// The text of an SQL tab, and the lines it has.
///
/// Observed by hand: the setter that the Observable macro writes compares the old and the new text before it tells anyone,
/// which took 100 ms per key in a script of 20,000 lines. The editor says what it changed, so its texts need no comparison.
@MainActor
@Observable
final class SQLTabText {
    enum Change: Equatable {
        /// By the editor, which reported its edits before.
        case edited
        /// By anyone else.
        case replaced
    }

    @ObservationIgnored private var stored: String
    @ObservationIgnored private var lines: SQLLineIndex
    @ObservationIgnored private var linesAreStale = false
    /// The editor's edits that the next text it sets has; `nil` when the next text is not the editor's.
    @ObservationIgnored private var reportedEdits: Int?

    init(_ text: String) {
        stored = text
        lines = SQLLineIndex(text)
    }

    var value: String {
        access(keyPath: \.value)
        return stored
    }

    /// The editor has made `edits`, and sets the text they lead to next.
    func editorDidEdit(_ edits: [SQLTextEdit]) {
        reportedEdits = edits.count
        for edit in edits where !linesAreStale {
            if !lines.apply(edit) { linesAreStale = true }
        }
    }

    /// Sets the text and has `follow` do what depends on it. Observers are told if it is another text: after the editor's
    /// edits it is, and without any it is not; any other text is compared.
    func set(_ text: String, _ follow: (Change) -> Void) {
        guard let edits = reportedEdits else {
            replace(by: text, follow)
            return
        }
        reportedEdits = nil
        guard edits > 0 else { return follow(.edited) }
        withMutation(keyPath: \.value) {
            stored = text
            if linesAreStale { countLines() }
            follow(.edited)
        }
    }

    private func replace(by text: String, _ follow: (Change) -> Void) {
        // By UTF-16 unit: Swift's `==` also equates texts whose offsets differ (`é` and `e` + U+0301).
        guard !(stored as NSString).isEqual(to: text) else {
            stored = text
            countLines()
            return follow(.replaced)
        }
        withMutation(keyPath: \.value) {
            stored = text
            countLines()
            follow(.replaced)
        }
    }

    private func countLines() {
        lines = SQLLineIndex(stored)
        linesAreStale = false
    }

    /// 1-based line and column of an offset (O(log lines + line length)).
    func position(of offset: Int) -> SQLTextPosition {
        lines.position(of: offset, in: value as NSString)
    }
}

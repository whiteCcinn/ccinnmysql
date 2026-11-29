import Foundation
import MySQLKit

extension CompletionItem {
    /// A table, view or routine, by its plain name.
    init(object: SchemaSnapshot.ObjectEntry) {
        let kind: Kind = switch object.kind {
        case .table, .sequence, .trigger, .event: .table
        case .view, .systemView: .view
        case .procedure, .function: .routine
        }
        self.init(kind: kind, label: object.name, insertText: CompletionEngine.quoteIfNeeded(object.name), detail: object.kind.displayName,
                  documentation: object.comment.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// A column by its plain name; `source` is the table or alias that has it.
    init(column name: String, info: ColumnInfo?, source: String?, insertText: String? = nil, relevance: Int = 0) {
        let detail = [info?.columnType, source].compactMap { $0 }.joined(separator: " · ")
        self.init(kind: .column, label: name, insertText: insertText ?? CompletionEngine.quoteIfNeeded(name),
                  detail: detail.isEmpty ? nil : detail, documentation: info.flatMap(Self.documentation), relevance: relevance)
    }

    /// What a column is: its key, whether it may be NULL, and its comment.
    private static func documentation(of column: ColumnInfo) -> String? {
        var parts: [String] = []
        switch column.columnKey.uppercased() {
        case "PRI": parts.append("Primary key")
        case "UNI": parts.append("Unique")
        case "MUL": parts.append("Indexed")
        default: break
        }
        if !column.isNullable { parts.append("NOT NULL") }
        if column.isAutoIncrement { parts.append("AUTO_INCREMENT") }
        if let comment = column.comment, !comment.isEmpty { parts.append(comment) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The same suggestion with another text, as a position needs it.
    func with(label: String? = nil, insertText: String? = nil, detail: String? = nil, caretOffset: Int? = nil,
              continues: Bool? = nil, trailingSpace: Bool? = nil) -> CompletionItem {
        var item = CompletionItem(kind: kind, label: label ?? self.label, insertText: insertText ?? self.insertText,
                                  detail: detail ?? self.detail, documentation: documentation, relevance: relevance,
                                  caretOffset: caretOffset ?? self.caretOffset, continues: continues ?? self.continues,
                                  trailingSpace: trailingSpace ?? self.trailingSpace)
        item.matchedRanges = matchedRanges
        return item
    }
}

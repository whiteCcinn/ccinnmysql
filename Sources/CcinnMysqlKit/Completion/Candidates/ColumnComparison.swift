import Foundation
import MySQLKit

/// A column on the other side of a comparison: which columns and values fit it.
struct ColumnComparison {
    let source: Int
    let column: ScopeColumn
    /// Columns the schema relates to it.
    private let related: Set<ScopeColumn.Origin>
    private let family: ColumnTypeFamily?

    init(source: Int, column: ScopeColumn, schema: SchemaSnapshot) {
        self.source = source
        self.column = column
        family = column.info.map { ColumnTypeFamily($0.columnType) }
        var related = Set<ScopeColumn.Origin>()
        if let origin = column.origin {
            for relationship in schema.relationshipsByTable[origin.table] ?? [] {
                let pairs = zip(relationship.fromColumns, relationship.toColumns).map { ($0.lowercased(), $1.lowercased()) }
                for (from, to) in pairs {
                    if relationship.from == origin.table, from == origin.column {
                        related.insert(ScopeColumn.Origin(table: relationship.to, column: to))
                    }
                    if relationship.to == origin.table, to == origin.column {
                        related.insert(ScopeColumn.Origin(table: relationship.from, column: from))
                    }
                }
            }
        }
        self.related = related
    }

    /// How well `candidate` of source `index` fits; `nil` when nothing speaks for it.
    func relevance(of candidate: ScopeColumn, ofSource index: Int) -> Int? {
        let isItself = index == source && candidate.key == column.key
        if isItself { return nil }
        if let origin = candidate.origin, related.contains(origin) { return CompletionRelevance.relatedColumn }
        if index != source, candidate.key == column.key { return CompletionRelevance.sameNameColumn }
        guard let family, family != .unknown, let info = candidate.info, ColumnTypeFamily(info.columnType) == family else { return nil }
        return CompletionRelevance.sameTypeColumn
    }

    /// The values an ENUM or SET column can have, in their declared order.
    var values: [String] { column.info.map { Self.values(ofType: $0.columnType) } ?? [] }

    /// `enum('a','it''s')` → `a`, `it's`; the server writes a backslash as two.
    static func values(ofType type: String) -> [String] {
        let start = type.prefix(5).lowercased()
        guard start.hasPrefix("enum(") || start.hasPrefix("set(") else { return [] }
        var values: [String] = []
        var value = String.UnicodeScalarView()
        var isInside = false
        var isEscaped = false
        var justClosed = false
        for scalar in type.unicodeScalars.drop(while: { $0 != "(" }).dropFirst() {
            if isEscaped {
                isEscaped = false
                value.append(unescaped(scalar))
            } else if isInside {
                switch scalar {
                case "\\": isEscaped = true
                case "'":
                    isInside = false
                    justClosed = true
                    values.append(String(value))
                default: value.append(scalar)
                }
            } else if scalar == "'" {
                // Right after a closing quote it is a doubled one: the value goes on.
                if justClosed, let last = values.popLast() {
                    value = last.unicodeScalars
                    value.append("'")
                } else {
                    value = String.UnicodeScalarView()
                }
                isInside = true
                justClosed = false
            } else {
                justClosed = false
                if scalar == ")" { break }
            }
        }
        return values
    }

    private static func unescaped(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar {
        case "n": "\n"
        case "r": "\r"
        case "0": "\0"
        default: scalar
        }
    }
}

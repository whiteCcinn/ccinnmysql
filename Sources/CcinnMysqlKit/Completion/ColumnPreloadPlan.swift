import Foundation
import MySQLKit

/// Which tables of a database completion loads columns for in the background, and in which order.
public struct ColumnPreloadPlan: Sendable, Equatable {
    /// At most this many tables of one database are loaded without being asked for.
    public static let tableLimit = 2_000
    /// Tables per query.
    public static let batchSize = 200

    /// Tables the editor names; they load first, in a query of their own.
    public let named: [String]
    public let others: [String]

    /// Up to `limit` tables and views of `index` that are not `known` yet, as the server spells them.
    public init(index: SchemaIndex, named wanted: Set<TableKey>, limit: Int, known: (TableKey) -> Bool) {
        var named: [String] = []
        var others: [String] = []
        for object in index.objects where object.kind == .table || object.kind == .view {
            let key = TableKey(database: index.database, table: object.name)
            guard !known(key) else { continue }
            if wanted.contains(key) {
                named.append(object.name)
            } else if others.count < limit {
                others.append(object.name)
            }
        }
        let budget = max(0, limit)
        self.named = Array(named.prefix(budget))
        self.others = Array(others.prefix(budget - self.named.count))
    }

    public var batches: [[String]] { Self.batches(of: named) + Self.batches(of: others) }

    public static func batches(of tables: [String]) -> [[String]] {
        stride(from: 0, to: tables.count, by: batchSize).map { (start: Int) -> [String] in
            Array(tables[start..<min(start + batchSize, tables.count)])
        }
    }
}

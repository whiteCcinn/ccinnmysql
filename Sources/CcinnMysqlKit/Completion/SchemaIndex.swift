import Foundation
import MySQLKit
import os

/// One database's objects, prepared for completion once per load and shared by every snapshot and request since.
/// Preparing 20,000 objects takes tens of milliseconds: make one where the load runs, not on the main actor.
public final class SchemaIndex: Sendable {
    public let database: String
    public let objects: [SchemaSnapshot.ObjectEntry]
    /// Base tables (and sequences).
    let tables: CompletionSegment
    let views: CompletionSegment
    let procedures: CompletionSegment
    /// Stored functions.
    let functions: CompletionSegment
    private let positionByName: [String: Int]
    private let relationByName: [String: Int]
    private let directory = OSAllocatedUnfairLock<PreparedColumns?>(initialState: nil)

    public init(database: String, objects: [SchemaSnapshot.ObjectEntry]) {
        self.database = database
        self.objects = objects
        func segment(_ kinds: Set<ObjectKind>) -> CompletionSegment {
            CompletionSegment(named: objects.filter { kinds.contains($0.kind) }.map(CompletionItem.init(object:)))
        }
        tables = segment([.table, .sequence])
        views = segment([.view, .systemView])
        procedures = segment([.procedure])
        functions = segment([.function])
        let positions = objects.enumerated().map { ($1.name.lowercased(), $0) }
        positionByName = Dictionary(positions, uniquingKeysWith: { first, _ in first })
        relationByName = Dictionary(positions.filter { objects[$0.1].kind.isRelation }, uniquingKeysWith: { first, _ in first })
    }

    /// Case-insensitive, O(1).
    public func object(named name: String) -> SchemaSnapshot.ObjectEntry? {
        positionByName[name.lowercased()].map { objects[$0] }
    }

    /// The table, view or sequence of that name; a routine may have the same one. Case-insensitive, O(1).
    func relation(named name: String) -> SchemaSnapshot.ObjectEntry? {
        relationByName[name.lowercased()].map { objects[$0] }
    }

    /// The columns of this database's tables among `columnsByTable`, prepared again only for tables whose columns
    /// changed since the last call.
    func columnDirectory(_ columnsByTable: [TableKey: [ColumnInfo]]) -> ColumnDirectory {
        let prepared = directory.withLock { $0 }
        // The snapshots of one load share their storage, so comparing them costs nothing.
        if let prepared, prepared.columns == columnsByTable { return prepared.directory }
        let fresh = ColumnDirectory(columnsByTable, of: self, reusing: prepared?.directory)
        directory.withLock { $0 = PreparedColumns(columns: columnsByTable, directory: fresh) }
        return fresh
    }

    private struct PreparedColumns: Sendable {
        let columns: [TableKey: [ColumnInfo]]
        let directory: ColumnDirectory
    }
}

/// The columns of a database's loaded tables, for positions where any of them may stand. Immutable.
final class ColumnDirectory: Sendable {
    /// As many columns as one list considers.
    static let maxColumns = 20_000

    struct Entry: Sendable {
        /// As the database spells it.
        let table: String
        let source: [ColumnInfo]
        /// In table order; found by name.
        let columns: CompletionSegment
    }

    /// In natural order of the tables.
    let entries: [Entry]

    init(_ columnsByTable: [TableKey: [ColumnInfo]], of index: SchemaIndex, reusing previous: ColumnDirectory?) {
        let database = index.database.lowercased()
        var tables: [(name: String, sortKey: [UInt8], columns: [ColumnInfo])] = []
        for (key, columns) in columnsByTable where key.database == database {
            guard let name = index.relation(named: key.table)?.name else { continue }
            tables.append((name, Array(key.table.utf8), columns))
        }
        tables.sort { CompletionRanking.naturalCompare($0.sortKey, $1.sortKey) < 0 }
        let known = Dictionary((previous?.entries ?? []).map { ($0.table, $0) }, uniquingKeysWith: { first, _ in first })
        var entries: [Entry] = []
        var total = 0
        for table in tables {
            total += table.columns.count
            guard total <= Self.maxColumns else { break }
            if let entry = known[table.name], entry.source == table.columns {
                entries.append(entry)
                continue
            }
            let items = table.columns.map { CompletionItem(column: $0.name, info: $0, source: table.name) }
            entries.append(Entry(table: table.name, source: table.columns, columns: CompletionSegment(ordered: items)))
        }
        self.entries = entries
    }
}

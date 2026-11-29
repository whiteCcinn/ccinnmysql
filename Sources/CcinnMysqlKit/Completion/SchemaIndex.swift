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
    private let prepared = OSAllocatedUnfairLock(initialState: PreparedColumns())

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

    /// Prepares the columns of this database's tables among `columnsByTable`. For the load that brings them, off the main
    /// actor, before it publishes them (and for a new index, the columns already cached): 2,000 tables take some 10 ms,
    /// which the first list that names no table would pay instead. It saves time only; lists are the same without it.
    public func prepareColumns(_ columnsByTable: [TableKey: [ColumnInfo]]) {
        let known = prepared.withLock { $0.entries }
        let database = database.lowercased()
        var fresh: [String: ColumnDirectory.Entry] = [:]
        for (key, columns) in columnsByTable where key.database == database {
            if let entry = known[key.table], entry.source == columns { continue }
            fresh[key.table] = entry(key.table, columns)
        }
        guard !fresh.isEmpty else { return }
        let added = fresh
        prepared.withLock { $0.entries.merge(added) { _, new in new } }
    }

    /// The columns of this database's tables among `columnsByTable`, prepared again only for tables whose columns
    /// changed since they were prepared last.
    func columnDirectory(_ columnsByTable: [TableKey: [ColumnInfo]]) -> ColumnDirectory {
        let state = prepared.withLock { $0 }
        // The snapshots of one load share their storage, so comparing them costs nothing.
        if let last = state.last, last.columns == columnsByTable { return last.directory }
        let database = database.lowercased()
        var entries: [ColumnDirectory.Entry] = []
        var fresh: [String: ColumnDirectory.Entry] = [:]
        for (key, columns) in columnsByTable where key.database == database {
            if let entry = state.entries[key.table], entry.source == columns {
                entries.append(entry)
            } else if let entry = entry(key.table, columns) {
                entries.append(entry)
                fresh[key.table] = entry
            }
        }
        let directory = ColumnDirectory(entries)
        let added = fresh
        prepared.withLock { state in
            state.entries.merge(added) { _, new in new }
            state.last = (columnsByTable, directory)
        }
        return directory
    }

    /// The prepared columns of a table, for tests.
    func preparedColumns(ofLowercased table: String) -> CompletionSegment? {
        prepared.withLock { $0.entries[table]?.columns }
    }

    /// `nil` for a table the object list does not have.
    private func entry(_ table: String, _ columns: [ColumnInfo]) -> ColumnDirectory.Entry? {
        let name: String
        let rank: Int
        if let position = tables.index(ofLowercased: table) {
            (name, rank) = (tables.items[position].label, position)
        } else if let position = views.index(ofLowercased: table) {
            (name, rank) = (views.items[position].label, tables.items.count + position)
        } else {
            return nil
        }
        let items = columns.map { CompletionItem(column: $0.name, info: $0, source: name) }
        return ColumnDirectory.Entry(table: name, rank: rank, source: columns, columns: CompletionSegment(ordered: items))
    }

    private struct PreparedColumns: Sendable {
        /// By lower-cased table; at most one per table of the list, so never more than that.
        var entries: [String: ColumnDirectory.Entry] = [:]
        /// The answer of the last request.
        var last: (columns: [TableKey: [ColumnInfo]], directory: ColumnDirectory)?
    }
}

/// The columns of a database's loaded tables, for positions where any of them may stand. Immutable.
final class ColumnDirectory: Sendable {
    /// As many columns as one list considers.
    static let maxColumns = 20_000

    struct Entry: Sendable {
        /// As the database spells it.
        let table: String
        /// Tables before views, each in natural order.
        let rank: Int
        let source: [ColumnInfo]
        /// In table order; found by name.
        let columns: CompletionSegment
    }

    /// By rank.
    let entries: [Entry]

    init(_ unordered: [Entry]) {
        var total = 0
        entries = Array(unordered.sorted { $0.rank < $1.rank }.prefix { (entry: Entry) -> Bool in
            total += entry.source.count
            return total <= Self.maxColumns
        })
    }
}

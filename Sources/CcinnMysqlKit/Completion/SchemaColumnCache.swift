import Foundation
import MySQLKit

/// The columns completion knows, by table: when each list loaded, which tables were not found lately, and which loads
/// in flight must not be believed any more (`epoch`). A value; its owner decides what to load.
public struct SchemaColumnCache: Sendable {
    /// Beyond this many dropped tables, loads in flight are distrusted altogether instead of table by table.
    public static let maxTrackedInvalidations = 10_000

    public private(set) var columns: [TableKey: [ColumnInfo]] = [:]
    /// Grows with every invalidation. A load remembers the epoch it started in and passes it to `store`.
    public private(set) var epoch: UInt64 = 0
    private var loadedAt: [TableKey: Date] = [:]
    /// Tables a load did not find, or could not load.
    private var failures: [TableKey: SchemaLoadFailure] = [:]
    private var invalidatedAt: [TableKey: UInt64] = [:]
    private var clearedAt: UInt64 = 0

    public init() {}

    var trackedInvalidations: Int { invalidatedAt.count }

    /// Not cached, and not missing, refused or unreachable too lately (`SchemaCachePolicy`).
    public func needsLoad(_ key: TableKey, now: Date) -> Bool {
        columns[key] == nil && SchemaCachePolicy.mayRetry(failures[key], now: now)
    }

    /// Cached lists older than `SchemaCachePolicy.maxAge`, unless reloading them failed too lately.
    public func stale(now: Date) -> Set<TableKey> {
        var keys = Set<TableKey>()
        for (key, date) in loadedAt where SchemaCachePolicy.isStale(loadedAt: date, now: now) {
            if SchemaCachePolicy.mayRetry(failures[key], now: now) { keys.insert(key) }
        }
        return keys
    }

    /// `database` in any letter case.
    public func count(in database: String) -> Int {
        let wanted = database.lowercased()
        return columns.keys.reduce(0) { (count: Int, key: TableKey) -> Int in key.database == wanted ? count + 1 : count }
    }

    /// Takes the answer of a load that asked for `asked` and started in `epoch`; tables not in `found` do not exist (any
    /// more). Returns whether any cached list changed.
    public mutating func store(_ found: [TableKey: [ColumnInfo]], asked: some Sequence<TableKey>, startedAt epoch: UInt64, now: Date) -> Bool {
        guard epoch >= clearedAt else { return false }
        var changed = false
        for key in asked where (invalidatedAt[key] ?? 0) <= epoch {
            if let list = found[key] {
                if columns[key] != list {
                    columns[key] = list
                    changed = true
                }
                loadedAt[key] = now
                failures[key] = nil
            } else {
                if columns.removeValue(forKey: key) != nil { changed = true }
                loadedAt[key] = nil
                failures[key] = SchemaLoadFailure(.refused, at: now)
            }
        }
        return changed
    }

    /// The load of `keys` that started in `epoch` failed: what is cached stays, and nothing of it is asked again for a
    /// while.
    public mutating func recordFailure(_ keys: some Sequence<TableKey>, _ reason: SchemaLoadFailure.Reason, startedAt epoch: UInt64, now: Date) {
        guard epoch >= clearedAt else { return }
        for key in keys where (invalidatedAt[key] ?? 0) <= epoch { failures[key] = SchemaLoadFailure(reason, at: now) }
    }

    /// The server answers again: what could not be reached is asked for at once.
    public mutating func forgetConnectionFailures() {
        failures = failures.filter { $0.value.reason != .connection }
    }

    /// Drops `keys` and distrusts their loads in flight. Returns whether any of them was cached.
    @discardableResult
    public mutating func invalidate(_ keys: some Sequence<TableKey>) -> Bool {
        epoch += 1
        var changed = false
        for key in keys {
            if columns.removeValue(forKey: key) != nil { changed = true }
            loadedAt[key] = nil
            failures[key] = nil
            invalidatedAt[key] = epoch
        }
        if invalidatedAt.count > Self.maxTrackedInvalidations {
            invalidatedAt.removeAll()
            clearedAt = epoch
        }
        return changed
    }

    public mutating func removeAll() {
        epoch += 1
        clearedAt = epoch
        columns.removeAll()
        loadedAt.removeAll()
        failures.removeAll()
        invalidatedAt.removeAll()
    }

    /// Forgets the tables of databases not in `databases` (lower-cased). Returns whether any was cached.
    public mutating func keep(databases: Set<String>) -> Bool {
        let gone = columns.keys.filter { !databases.contains($0.database) }
        guard !gone.isEmpty else { return false }
        return invalidate(gone)
    }

    /// The server's answer for `database`, by completion key. Where tables differ only by letter case
    /// (lower_case_table_names=0) their key is one: it gets the columns of the table `preferred` names for the key's
    /// (lower-cased) table, then those only the others have, so no column that exists is missing.
    public static func byKey(_ answer: [String: [ColumnInfo]], database: String, preferred: (String) -> String?) -> [TableKey: [ColumnInfo]] {
        var byKey: [TableKey: [ColumnInfo]] = [:]
        byKey.reserveCapacity(answer.count)
        for table in answer.keys.sorted() {
            guard let list = answer[table] else { continue }
            let key = TableKey(database: database, table: table)
            guard let other = byKey[key] else {
                byKey[key] = list
                continue
            }
            byKey[key] = preferred(key.table) == table ? union(list, other) : union(other, list)
        }
        return byKey
    }

    private static func union(_ first: [ColumnInfo], _ second: [ColumnInfo]) -> [ColumnInfo] {
        let names = Set(first.map { $0.name.lowercased() })
        return first + second.filter { !names.contains($0.name.lowercased()) }
    }
}

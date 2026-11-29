import Foundation
import MySQLKit

/// A column a source of a query block offers.
struct ScopeColumn: Sendable, Equatable {
    /// The table's column it comes from unchanged.
    struct Origin: Sendable, Hashable {
        let table: TableKey
        /// Lower-cased.
        let column: String

        init(table: TableKey, column: String) {
            self.table = table
            self.column = column.lowercased()
        }
    }

    /// As its source names it.
    let name: String
    /// Lower-cased, to compare.
    let key: String
    let origin: Origin?
    let info: ColumnInfo?

    init(name: String, origin: Origin? = nil, info: ColumnInfo? = nil) {
        self.name = name
        key = name.lowercased()
        self.origin = origin
        self.info = info
    }

    func renamed(_ name: String) -> ScopeColumn { ScopeColumn(name: name, origin: origin, info: info) }
}

/// The columns of one source, each name once, found by name.
struct ScopeColumns: Sendable {
    static let none = ScopeColumns([])

    let list: [ScopeColumn]
    private let indexByKey: [String: Int]

    init(_ columns: [ScopeColumn]) {
        var list: [ScopeColumn] = []
        list.reserveCapacity(columns.count)
        var indexByKey: [String: Int] = [:]
        indexByKey.reserveCapacity(columns.count)
        for column in columns where !column.key.isEmpty && indexByKey[column.key] == nil {
            indexByKey[column.key] = list.count
            list.append(column)
        }
        self.list = list
        self.indexByKey = indexByKey
    }

    /// Case-insensitive.
    func column(named name: String) -> ScopeColumn? { column(withKey: name.lowercased()) }

    /// By its lower-cased name.
    func column(withKey key: String) -> ScopeColumn? { indexByKey[key].map { list[$0] } }
}

/// A table, derived table, common table or table function whose columns a position can name.
struct ScopeSource: Sendable {
    let outline: SQLOutline.Source
    /// 0 for the sources of the position's own block, 1 for those of the block around it, ….
    let level: Int
    /// The base table, unless it is a derived or common table.
    let table: TableKey?
    let columns: ScopeColumns
    /// Its columns have loaded (or are written in the statement).
    let isKnown: Bool

    /// The name its columns are qualified with.
    var qualifier: String? { outline.qualifier }

    /// The table's name as written; `nil` for a derived table.
    var tableName: String? {
        if case let .table(path) = outline.kind { return path.last }
        return nil
    }

    func isNamed(_ name: String) -> Bool { qualifier?.caseInsensitiveCompare(name) == .orderedSame }
}

/// Which sources the blocks of a statement see and which columns those have. A value that remembers what it resolved
/// (and which schema that lacked) for one request.
struct CompletionScope {
    let outline: SQLOutline
    let schema: SchemaSnapshot
    /// Tables whose columns the answer needs and the snapshot does not have, in the order they were met.
    private(set) var missingColumns: [TableKey] = []
    private(set) var missingDatabases: [String] = []

    /// Common and derived tables nested deeper than this have no columns.
    static let maxDepth = 64
    /// As many columns as MySQL lets a table have; `*` of more stops there.
    static let maxColumns = 4_096

    private var resolved: [Int: [ScopeColumn]] = [:]
    private var resolving: Set<Int> = []
    private var tables: [TableKey: ScopeColumns] = [:]
    /// Per block, the common tables a name in it may refer to, by lower-cased name.
    private var commonTables: [Int: [String: SQLOutline.CommonTable]] = [:]
    private var reported: Set<TableKey> = []

    init(outline: SQLOutline, schema: SchemaSnapshot) {
        self.outline = outline
        self.schema = schema
    }

    // MARK: Blocks

    func block(_ index: Int) -> SQLOutline.Block? { outline.blocks.indices.contains(index) ? outline.blocks[index] : nil }

    /// The first branch of the set operation `index` is a branch of; `index` itself otherwise.
    func firstBranch(of index: Int) -> Int {
        guard let block = block(index), case let .setOperationBranch(first) = block.nesting, first != index, self.block(first) != nil else {
            return index
        }
        return first
    }

    /// The block's own sources and those of the enclosing blocks it may refer to, innermost first. `limit` leaves out the
    /// block's own sources that end after it (`ON` sees the tables before it).
    mutating func visibleSources(of index: Int, before limit: Int? = nil) -> [ScopeSource] {
        var result: [ScopeSource] = []
        for visible in visibleBlocks(of: index) {
            let limit = visible.level == 0 ? limit : visible.limit
            result += sources(of: visible.block, level: visible.level, before: limit)
        }
        return result
    }

    /// The same without resolving their columns: what a qualifier may name.
    func visibleOutlineSources(of index: Int, before limit: Int? = nil) -> [(block: Int, level: Int, source: SQLOutline.Source)] {
        var result: [(block: Int, level: Int, source: SQLOutline.Source)] = []
        for visible in visibleBlocks(of: index) {
            let limit = visible.level == 0 ? limit : visible.limit
            for source in block(visible.block)?.sources ?? [] where limit.map({ source.range.upperBound <= $0 }) ?? true {
                result.append((visible.block, visible.level, source))
            }
        }
        return result
    }

    /// `index`, then the blocks around it as far as it may refer to their sources; of a block around a LATERAL table only
    /// the sources before that table.
    private func visibleBlocks(of index: Int) -> [(block: Int, level: Int, limit: Int?)] {
        guard block(index) != nil else { return [] }
        var result: [(block: Int, level: Int, limit: Int?)] = [(index, 0, nil)]
        var current = index
        while result.count <= Self.maxDepth, let block = block(firstBranch(of: current)), let parent = block.parent, parent < current {
            switch block.nesting {
            case .statement, .derivedTable, .commonTable, .setOperationBranch: return result
            case .subquery: result.append((parent, result.count, nil))
            case .lateral: result.append((parent, result.count, block.range.lowerBound))
            }
            current = parent
        }
        return result
    }

    // MARK: Common tables

    /// The common tables a table name in `index` may refer to, innermost first.
    func visibleCommonTables(in index: Int) -> [SQLOutline.CommonTable] {
        var result: [SQLOutline.CommonTable] = []
        var current = index
        var body: Int?
        for _ in 0...Self.maxDepth {
            let owner = firstBranch(of: current)
            guard let block = block(owner) else { return result }
            var visible = block.commonTables[...]
            if let body, let position = visible.firstIndex(where: { $0.body == body }) {
                // Inside a definition: those before it, and itself when recursive.
                visible = visible[position].isRecursive ? visible[...position] : visible[..<position]
            }
            result += visible
            body = block.nesting == .commonTable ? owner : nil
            guard let parent = block.parent, parent < current else { return result }
            current = parent
        }
        return result
    }

    private mutating func commonTable(named name: String, in index: Int) -> SQLOutline.CommonTable? {
        if let known = commonTables[index] { return known[name.lowercased()] }
        let visible = visibleCommonTables(in: index).map { ($0.name.lowercased(), $0) }
        let byName = Dictionary(visible, uniquingKeysWith: { innermost, _ in innermost })
        commonTables[index] = byName
        return byName[name.lowercased()]
    }

    // MARK: Columns

    mutating func sources(of index: Int, level: Int = 0, before limit: Int? = nil) -> [ScopeSource] {
        guard let block = block(index) else { return [] }
        var result: [ScopeSource] = []
        for source in block.sources where limit.map({ source.range.upperBound <= $0 }) ?? true {
            result.append(resolve(source, in: index, level: level))
        }
        return result
    }

    /// `source` of block `index` with its columns; those that have not loaded are reported missing.
    mutating func resolve(_ source: SQLOutline.Source, in index: Int, level: Int = 0) -> ScopeSource {
        let columns = columns(of: source, in: index, reportsMissing: true)
        let table = baseTable(of: source, in: index)
        return ScopeSource(outline: source, level: level, table: table, columns: columns ?? .none, isKnown: columns != nil)
    }

    /// The columns of a table that may not be a source at all.
    mutating func columns(ofTable path: [String]) -> ScopeColumns? { columns(ofBaseTable: path, reportsMissing: true) }

    /// The base table `source` names, if it names one.
    mutating func baseTable(of source: SQLOutline.Source, in index: Int) -> TableKey? {
        guard case let .table(path) = source.kind else { return nil }
        if path.count == 1, commonTable(named: path[0], in: index) != nil { return nil }
        return tableKey(path)
    }

    func tableKey(_ path: [String]) -> TableKey? {
        guard let table = path.last, let database = path.count >= 2 ? path[path.count - 2] : schema.currentDatabase else { return nil }
        return TableKey(database: database, table: table)
    }

    private mutating func columns(of source: SQLOutline.Source, in index: Int, reportsMissing: Bool) -> ScopeColumns? {
        let columns: ScopeColumns?
        switch source.kind {
        case let .function(_, names):
            columns = ScopeColumns(names.map { ScopeColumn(name: $0) })
        case let .derived(block):
            columns = block.map { ScopeColumns(outputColumns(of: firstBranch(of: $0))) } ?? ScopeColumns.none
        case let .table(path):
            if path.count == 1, let common = commonTable(named: path[0], in: index) {
                let outputs = common.body.map { outputColumns(of: firstBranch(of: $0)) } ?? []
                columns = ScopeColumns(Self.renamed(outputs, common.columns))
            } else {
                columns = self.columns(ofBaseTable: path, reportsMissing: reportsMissing)
            }
        }
        guard let names = source.columnAliases else { return columns }
        return ScopeColumns(Self.renamed(columns?.list ?? [], names))
    }

    /// `AS t (a, b)`: the names by position.
    private static func renamed(_ columns: [ScopeColumn], _ names: [String]?) -> [ScopeColumn] {
        guard let names, !names.isEmpty else { return columns }
        return names.enumerated().map { index, name in
            index < columns.count && names.count == columns.count ? columns[index].renamed(name) : ScopeColumn(name: name)
        }
    }

    private mutating func columns(ofBaseTable path: [String], reportsMissing: Bool) -> ScopeColumns? {
        guard let key = tableKey(path) else { return nil }
        if let columns = tables[key] { return columns }
        guard let loaded = schema.columnsByTable[key] else {
            if reportsMissing { reportMissing(key) }
            return nil
        }
        let columns = ScopeColumns(loaded.map { info in
            ScopeColumn(name: info.name, origin: ScopeColumn.Origin(table: key, column: info.name), info: info)
        })
        tables[key] = columns
        return columns
    }

    /// The columns block `index` returns, unnamed ones with an empty name.
    mutating func outputColumns(of index: Int) -> [ScopeColumn] {
        if let columns = resolved[index] { return columns }
        guard let block = block(index), resolving.count < Self.maxDepth, resolving.insert(index).inserted else { return [] }
        var columns: [ScopeColumn] = []
        for output in block.outputs {
            guard columns.count < Self.maxColumns else { break }
            switch output.value {
            case let .star(qualifier):
                var budget = Self.maxColumns
                for source in block.sources where qualifier.isEmpty || Self.names(source, qualifier) {
                    let list = self.columns(of: source, in: index, reportsMissing: true)?.list ?? []
                    guard budget > 0 else { break }
                    columns += list.prefix(budget)
                    budget -= list.count
                }
            case let .column(path):
                columns.append(column(path, in: block, index).renamed(output.name ?? ""))
            case .expression:
                columns.append(ScopeColumn(name: output.alias ?? ""))
            }
        }
        resolving.remove(index)
        resolved[index] = columns
        return columns
    }

    /// What `path` names among the sources of a block, when that is known; looks only where the schema has loaded.
    private mutating func column(_ path: [String], in block: SQLOutline.Block, _ index: Int) -> ScopeColumn {
        let name = path.last ?? ""
        let qualifier = Array(path.dropLast())
        for source in block.sources where qualifier.isEmpty || Self.names(source, qualifier) {
            if let column = columns(of: source, in: index, reportsMissing: false)?.column(named: name) { return column }
        }
        return ScopeColumn(name: name)
    }

    /// `qualifier` (`o`, `shop.orders`) names `source`.
    static func names(_ source: SQLOutline.Source, _ qualifier: [String]) -> Bool {
        guard let name = qualifier.last, let own = source.qualifier, own.caseInsensitiveCompare(name) == .orderedSame else { return false }
        guard qualifier.count >= 2 else { return true }
        guard source.alias == nil, case let .table(path) = source.kind else { return false }
        let database = qualifier[qualifier.count - 2]
        // A table written without its database may be named with it.
        return path.count < 2 || path[path.count - 2].caseInsensitiveCompare(database) == .orderedSame
    }

    // MARK: Missing schema

    /// Asks for the columns of a table that exists as far as anyone knows.
    mutating func reportMissing(_ key: TableKey) {
        if let index = schema.indexes[key.database] {
            guard index.relation(named: key.table) != nil else { return }
        } else {
            guard needsDatabase(key.database) else { return }
        }
        if reported.insert(key).inserted { missingColumns.append(key) }
    }

    /// Asks for a database's objects; `false` when there is no such database.
    @discardableResult
    mutating func needsDatabase(_ name: String) -> Bool {
        guard schema.indexes[name.lowercased()] == nil else { return true }
        let known = schema.databases.first { $0.caseInsensitiveCompare(name) == .orderedSame }
        let isCurrent = schema.currentDatabase?.caseInsensitiveCompare(name) == .orderedSame
        guard known != nil || isCurrent || schema.databases.isEmpty else { return false }
        let database = known ?? schema.currentDatabase.flatMap { isCurrent ? $0 : nil } ?? name
        if !missingDatabases.contains(database) { missingDatabases.append(database) }
        return true
    }
}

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

/// The columns of one source, each name once, found by name. Immutable; the sources that are one table, derived table or
/// common table share one, however often the statement reads it.
final class ScopeColumns: Sendable {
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
    /// As many columns as the plain names of one block are looked for in.
    private static let maxPlainNames = 20_000

    private struct SourceKey: Hashable {
        let block: Int
        let range: Range<Int>
    }

    /// The columns of a block's sources by name, each the first source's that has it.
    private struct PlainNames {
        var columns: [String: ScopeColumn] = [:]
        /// Where they are from: kept, so that no other set takes the place of one that counted.
        var sets: [ScopeColumns] = []
    }

    private var resolved: [Int: [ScopeColumn]] = [:]
    private var resolving: Set<Int> = []
    private var tables: [TableKey: ScopeColumns] = [:]
    /// Per body of a derived or common table, its columns.
    private var bodies: [Int: ScopeColumns] = [:]
    /// Per source with names of its own (`AS d (a, b)`), its columns.
    private var renamedSources: [SourceKey: ScopeColumns] = [:]
    /// Per block, what its plain names mean.
    private var plainNames: [Int: PlainNames] = [:]
    /// Per block, its sources by what qualifies their columns (lower-cased).
    private var qualifiedSources: [Int: [String: [SQLOutline.Source]]] = [:]
    /// Per block with a WITH, what that defines.
    private var definitions: [Int: Definitions] = [:]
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

    /// The block's own sources and those of the enclosing blocks it may refer to, innermost first. `isVisible` leaves out
    /// own ones (a join's condition sees the tables it joins).
    mutating func visibleSources(of index: Int, where isVisible: (SQLOutline.Source) -> Bool = { _ in true }) -> [ScopeSource] {
        var result: [ScopeSource] = []
        for visible in visibleBlocks(of: index) {
            let limit = visible.limit
            result += sources(of: visible.block, level: visible.level) { (source: SQLOutline.Source) -> Bool in
                visible.level == 0 ? isVisible(source) : limit.map { source.range.upperBound <= $0 } ?? true
            }
        }
        return result
    }

    /// The same without resolving their columns: what a qualifier may name.
    func visibleOutlineSources(of index: Int) -> [(block: Int, level: Int, source: SQLOutline.Source)] {
        var result: [(block: Int, level: Int, source: SQLOutline.Source)] = []
        for visible in visibleBlocks(of: index) {
            let limit = visible.limit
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

    /// The definitions of one WITH by lower-cased name, in their order.
    private struct Definitions {
        var positions: [String: [Int]] = [:]
        /// The position of the definition a block is the body of.
        var positionOfBody: [Int: Int] = [:]
    }

    /// The common table a name means in `index`: the innermost WITH that defines it and can be seen from there.
    private mutating func commonTable(named name: String, in index: Int) -> SQLOutline.CommonTable? {
        let name = name.lowercased()
        var current = index
        var body: Int?
        for _ in 0...Self.maxDepth {
            let owner = firstBranch(of: current)
            guard let block = block(owner) else { return nil }
            if !block.commonTables.isEmpty {
                let definitions = definitions(of: block, owner)
                let own = body.flatMap { definitions.positionOfBody[$0] }
                // Inside a definition: those before it, and itself when recursive.
                let end = own.map { block.commonTables[$0].isRecursive ? $0 + 1 : $0 } ?? block.commonTables.count
                if let position = definitions.positions[name]?.first, position < end { return block.commonTables[position] }
            }
            body = block.nesting == .commonTable ? owner : nil
            guard let parent = block.parent, parent < current else { return nil }
            current = parent
        }
        return nil
    }

    private mutating func definitions(of block: SQLOutline.Block, _ owner: Int) -> Definitions {
        if let known = definitions[owner] { return known }
        var result = Definitions()
        for (position, table) in block.commonTables.enumerated() {
            result.positions[table.name.lowercased(), default: []].append(position)
            if let body = table.body { result.positionOfBody[body] = position }
        }
        definitions[owner] = result
        return result
    }

    // MARK: Columns

    mutating func sources(of index: Int, level: Int = 0, where isIncluded: (SQLOutline.Source) -> Bool = { _ in true }) -> [ScopeSource] {
        guard let block = block(index) else { return [] }
        var result: [ScopeSource] = []
        for source in block.sources where isIncluded(source) {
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
        guard let names = source.columnAliases else { return ownColumns(of: source, in: index, reportsMissing: reportsMissing) }
        let key = SourceKey(block: index, range: source.range)
        if let columns = renamedSources[key] { return columns }
        let own = ownColumns(of: source, in: index, reportsMissing: reportsMissing)
        let columns = ScopeColumns(Self.renamed(own?.list ?? [], names))
        // A table whose columns have yet to load may lend its types later in this request, but not its names.
        renamedSources[key] = columns
        return columns
    }

    /// The columns under the names the source gives them itself.
    private mutating func ownColumns(of source: SQLOutline.Source, in index: Int, reportsMissing: Bool) -> ScopeColumns? {
        switch source.kind {
        case let .function(_, names):
            return ScopeColumns(names.map { ScopeColumn(name: $0) })
        case let .derived(block):
            return block.map { columns(ofBody: firstBranch(of: $0), renamed: nil) } ?? ScopeColumns.none
        case let .table(path):
            guard path.count == 1, let common = commonTable(named: path[0], in: index) else {
                return columns(ofBaseTable: path, reportsMissing: reportsMissing)
            }
            guard let body = common.body else { return ScopeColumns(Self.renamed([], common.columns)) }
            return columns(ofBody: firstBranch(of: body), renamed: common.columns)
        }
    }

    /// The columns a query returns as a table; `names` are always the same ones for a body.
    private mutating func columns(ofBody body: Int, renamed names: [String]?) -> ScopeColumns {
        if let columns = bodies[body] { return columns }
        let columns = ScopeColumns(Self.renamed(outputColumns(of: body), names))
        // Not while the body is being resolved itself (a recursive table): it has no columns yet.
        if resolved[body] != nil { bodies[body] = columns }
        return columns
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
        /// What `*` stands for, however often it is written.
        var everything: [ScopeColumn]?
        for output in block.outputs {
            guard columns.count < Self.maxColumns else { break }
            switch output.value {
            case let .star(qualifier):
                let star: [ScopeColumn]
                if qualifier.isEmpty {
                    star = everything ?? expanded(block.sources, in: index)
                    everything = star
                } else {
                    star = expanded(sourcesNamed(qualifier, in: block, index), in: index)
                }
                columns += star.prefix(Self.maxColumns - columns.count)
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

    /// The columns of `sources` one after the other, as many as a table can have.
    private mutating func expanded(_ sources: [SQLOutline.Source], in index: Int) -> [ScopeColumn] {
        var columns: [ScopeColumn] = []
        for source in sources where columns.count < Self.maxColumns {
            let list = self.columns(of: source, in: index, reportsMissing: true)?.list ?? []
            columns += list.prefix(Self.maxColumns - columns.count)
        }
        return columns
    }

    /// What `path` names among the sources of a block, when that is known; looks only where the schema has loaded.
    private mutating func column(_ path: [String], in block: SQLOutline.Block, _ index: Int) -> ScopeColumn {
        let name = path.last ?? ""
        let qualifier = Array(path.dropLast())
        if qualifier.isEmpty { return plainNames(of: block, index).columns[name.lowercased()] ?? ScopeColumn(name: name) }
        for source in sourcesNamed(qualifier, in: block, index) {
            if let column = columns(of: source, in: index, reportsMissing: false)?.column(named: name) { return column }
        }
        return ScopeColumn(name: name)
    }

    private mutating func sourcesNamed(_ qualifier: [String], in block: SQLOutline.Block, _ index: Int) -> [SQLOutline.Source] {
        let byQualifier: [String: [SQLOutline.Source]]
        if let known = qualifiedSources[index] {
            byQualifier = known
        } else {
            byQualifier = Dictionary(grouping: block.sources) { $0.qualifier?.lowercased() ?? "" }
            qualifiedSources[index] = byQualifier
        }
        guard let name = qualifier.last?.lowercased() else { return [] }
        return (byQualifier[name] ?? []).filter { Self.names($0, qualifier) }
    }

    /// Prepared once per block; sources that share their columns count once.
    private mutating func plainNames(of block: SQLOutline.Block, _ index: Int) -> PlainNames {
        if let names = plainNames[index] { return names }
        var names = PlainNames()
        var seen = Set<ObjectIdentifier>()
        for source in block.sources {
            guard let columns = columns(of: source, in: index, reportsMissing: false), seen.insert(ObjectIdentifier(columns)).inserted else { continue }
            guard names.columns.count + columns.list.count <= Self.maxPlainNames else { break }
            names.sets.append(columns)
            for column in columns.list where names.columns[column.key] == nil { names.columns[column.key] = column }
        }
        plainNames[index] = names
        return names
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

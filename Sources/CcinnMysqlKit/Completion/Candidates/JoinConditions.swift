import Foundation
import MySQLKit

/// How two sources join: the columns that must be equal, pair by pair.
struct JoinCondition: Sendable, Hashable {
    struct Pair: Sendable, Hashable {
        /// The column of the table being joined.
        let joined: String
        /// The column of a source before it.
        let source: String
    }

    let pairs: [Pair]
    /// 0–100, as `SchemaRelationship.confidence`; names alone stay below `trusted`.
    let confidence: Int

    /// Joins at least this certain (declared or confirmed) come before the plain table.
    static let trusted = 90
}

/// A table that joins a source already there.
struct JoinPartner: Sendable, Hashable {
    let table: TableKey
    let condition: JoinCondition
}

/// Joins from the schema's relationships, and from names where the schema knows none.
struct JoinConditions {
    let schema: SchemaSnapshot

    /// How many sources, the nearest ones, are looked at for joins.
    static let maxSources = 32
    /// How many tables found by name alone are offered.
    static let maxInferredPartners = 20
    private static let foreignKeyConfidence = 40
    private static let sharedKeyConfidence = 30

    // MARK: Between two sources

    /// How `joined` joins `source`, the most certain first.
    func conditions(joining joined: ScopeSource, to source: ScopeSource) -> [JoinCondition] {
        var conditions: [JoinCondition] = []
        let joinedTables = Set(tables(of: joined))
        for table in tables(of: source) {
            for relationship in relationships(of: table) {
                let from = Side(table: relationship.from, columns: relationship.fromColumns)
                let to = Side(table: relationship.to, columns: relationship.toColumns)
                for (own, other) in [(from, to), (to, from)] where own.table == table && joinedTables.contains(other.table) {
                    if let pairs = pairs(joined, other, source, own) {
                        conditions.append(JoinCondition(pairs: pairs, confidence: relationship.confidence))
                    }
                }
            }
        }
        if conditions.isEmpty, hasNoRelationships(Array(joinedTables)), hasNoRelationships(tables(of: source)) {
            conditions = inferredConditions(joining: joined, to: source)
        }
        return Self.distinct(conditions.sorted { $0.confidence > $1.confidence })
    }

    /// One end of a relationship.
    private struct Side {
        let table: TableKey
        let columns: [String]
    }

    private func pairs(_ joined: ScopeSource, _ joinedSide: Side, _ source: ScopeSource, _ sourceSide: Side) -> [JoinCondition.Pair]? {
        guard !joinedSide.columns.isEmpty, joinedSide.columns.count == sourceSide.columns.count else { return nil }
        var pairs: [JoinCondition.Pair] = []
        for (joinedColumn, sourceColumn) in zip(joinedSide.columns, sourceSide.columns) {
            guard let left = name(of: joinedColumn, in: joinedSide.table, as: joined),
                  let right = name(of: sourceColumn, in: sourceSide.table, as: source) else { return nil }
            pairs.append(JoinCondition.Pair(joined: left, source: right))
        }
        return pairs
    }

    /// What `source` calls `column` of `table`; `nil` when it does not return it.
    private func name(of column: String, in table: TableKey, as source: ScopeSource) -> String? {
        if source.table == table { return source.columns.column(named: column)?.name ?? (source.isKnown ? nil : column) }
        let origin = ScopeColumn.Origin(table: table, column: column)
        return source.columns.list.first { $0.origin == origin }?.name
    }

    /// The tables whose columns `source` returns: itself, or what a derived table reads.
    private func tables(of source: ScopeSource) -> [TableKey] {
        if let table = source.table { return [table] }
        var seen = Set<TableKey>()
        return source.columns.list.compactMap { $0.origin?.table }.filter { seen.insert($0).inserted }
    }

    private func relationships(of table: TableKey) -> [SchemaRelationship] { schema.relationshipsByTable[table] ?? [] }

    private func hasNoRelationships(_ tables: [TableKey]) -> Bool { tables.allSatisfy { relationships(of: $0).isEmpty } }

    /// `orders.customer_id` = `customers.id` (or its `customer_id`), and columns of one name that are a key on one side.
    private func inferredConditions(joining joined: ScopeSource, to source: ScopeSource) -> [JoinCondition] {
        var conditions: [JoinCondition] = []
        if let name = source.tableName {
            for pair in references(from: joined.columns, to: source.columns, of: name) {
                conditions.append(JoinCondition(pairs: [.init(joined: pair.reference, source: pair.target)], confidence: Self.foreignKeyConfidence))
            }
        }
        if let name = joined.tableName {
            for pair in references(from: source.columns, to: joined.columns, of: name) {
                conditions.append(JoinCondition(pairs: [.init(joined: pair.target, source: pair.reference)], confidence: Self.foreignKeyConfidence))
            }
        }
        for column in joined.columns.list where column.key != "id" {
            guard let other = source.columns.column(withKey: column.key), Self.isUnique(column.info) || Self.isUnique(other.info) else { continue }
            conditions.append(JoinCondition(pairs: [.init(joined: column.name, source: other.name)], confidence: Self.sharedKeyConfidence))
        }
        return conditions
    }

    /// Columns like `customer_id` with the column of `customers` they name.
    private func references(from columns: ScopeColumns, to target: ScopeColumns, of table: String) -> [(reference: String, target: String)] {
        var result: [(reference: String, target: String)] = []
        let entities = Set(NamingHeuristics.withSingulars(NamingHeuristics.snakeCase(table)))
        for column in columns.list where column.key.hasSuffix("id") {
            guard let name = NamingHeuristics.stems(of: column.name), name.keyWord == "id", name.stems.contains(where: entities.contains) else { continue }
            if let key = target.column(withKey: "id") ?? target.column(withKey: column.key) { result.append((column.name, key.name)) }
        }
        return result
    }

    private static func isUnique(_ info: ColumnInfo?) -> Bool {
        guard let key = info?.columnKey.uppercased() else { return false }
        return key == "PRI" || key == "UNI"
    }

    private static func distinct(_ conditions: [JoinCondition]) -> [JoinCondition] {
        var seen = Set<[JoinCondition.Pair]>()
        return conditions.filter { seen.insert($0.pairs).inserted }
    }

    // MARK: Tables to join

    /// The tables that join `source`, the most certain first.
    func partners(of source: ScopeSource) -> [JoinPartner] {
        guard let table = source.table else { return [] }
        let known = relationships(of: table)
        let partners = known.isEmpty ? inferredPartners(of: source, table) : known.flatMap { self.partners($0, of: table, source) }
        var seen = Set<JoinPartner>()
        return partners.filter { seen.insert($0).inserted }.sorted { $0.condition.confidence > $1.condition.confidence }
    }

    private func partners(_ relationship: SchemaRelationship, of table: TableKey, _ source: ScopeSource) -> [JoinPartner] {
        var result: [JoinPartner] = []
        func add(_ partner: TableKey, _ joined: [String], _ own: [String]) {
            guard !joined.isEmpty, joined.count == own.count, exists(partner) else { return }
            let pairs = zip(joined, own).map { (joined: String, own: String) -> JoinCondition.Pair in
                JoinCondition.Pair(joined: joined, source: source.columns.column(named: own)?.name ?? own)
            }
            result.append(JoinPartner(table: partner, condition: JoinCondition(pairs: pairs, confidence: relationship.confidence)))
        }
        if relationship.from == table { add(relationship.to, relationship.toColumns, relationship.fromColumns) }
        if relationship.to == table { add(relationship.from, relationship.fromColumns, relationship.toColumns) }
        return result
    }

    /// Dropped tables may still have relationships.
    private func exists(_ table: TableKey) -> Bool {
        guard let index = schema.indexes[table.database] else { return true }
        return index.relation(named: table.table) != nil
    }

    /// Tables of the same database whose loaded columns name this one or are named by it.
    private func inferredPartners(of source: ScopeSource, _ table: TableKey) -> [JoinPartner] {
        guard source.isKnown, let index = schema.indexes[table.database] else { return [] }
        var result: [JoinPartner] = []
        func add(_ partner: String, _ joined: String, _ own: String, _ confidence: Int) {
            let key = TableKey(database: table.database, table: partner)
            guard key != table, relationships(of: key).isEmpty, result.count < Self.maxInferredPartners else { return }
            result.append(JoinPartner(table: key, condition: JoinCondition(pairs: [.init(joined: joined, source: own)], confidence: confidence)))
        }
        for column in source.columns.list where column.key.hasSuffix("id") {
            for name in referredTables(by: column.name) {
                guard let target = index.relation(named: name), let columns = schema.columnsByTable[TableKey(database: table.database, table: target.name)]
                else { continue }
                let key = columns.first { $0.name.lowercased() == "id" } ?? columns.first { $0.name.lowercased() == column.key }
                if let key { add(target.name, key.name, column.name, Self.foreignKeyConfidence) }
            }
        }
        let wanted = keysReferringTo(source, table)
        guard !wanted.isEmpty else { return result }
        for entry in index.columnDirectory(schema.columnsByTable).entries {
            for key in wanted where entry.table.lowercased() != table.table {
                guard let position = entry.columns.index(ofLowercased: key.column) else { continue }
                add(entry.table, entry.columns.items[position].label, key.own, key.confidence)
            }
        }
        return result
    }

    /// `customer_id` → `customer`, `customers`, ….
    private func referredTables(by column: String) -> [String] {
        guard let name = NamingHeuristics.stems(of: column), name.keyWord == "id" else { return [] }
        return name.stems.flatMap { (stem: String) -> [String] in
            let plural = stem.hasSuffix("y") ? String(stem.dropLast()) + "ies" : stem + "es"
            return [stem, stem + "s", plural]
        }
    }

    /// The lower-cased columns other tables would hold to refer to `source`, with its own column each refers to.
    private func keysReferringTo(_ source: ScopeSource, _ table: TableKey) -> [(column: String, own: String, confidence: Int)] {
        var result: [(column: String, own: String, confidence: Int)] = []
        for entity in NamingHeuristics.withSingulars(NamingHeuristics.snakeCase(table.table)) {
            let column = entity + "_id"
            if let own = source.columns.column(withKey: "id") ?? source.columns.column(withKey: column) {
                result.append((column, own.name, Self.foreignKeyConfidence))
            }
        }
        for column in source.columns.list where column.key != "id" && Self.isUnique(column.info) && result.count < 8 {
            result.append((column.key, column.name, Self.sharedKeyConfidence))
        }
        return result
    }
}

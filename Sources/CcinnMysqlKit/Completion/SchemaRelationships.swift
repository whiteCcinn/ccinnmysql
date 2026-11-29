import Foundation
import MySQLKit

/// How tables join, for completion: from declared foreign keys and from the knowledge base, merged.
public enum SchemaRelationships {
    /// Knowledge below this confidence is no suggestion (the default of join paths too). Names alone do not lift a shared
    /// key, nor anything a join on dates, above it.
    public static let minimumConfidence = 40

    /// Declared foreign keys, by the referencing table of `database`.
    public static func declared(_ keys: [String: [ForeignKeyInfo]], database: String) -> [SchemaRelationship] {
        var relationships: [SchemaRelationship] = []
        for table in keys.keys.sorted() {
            for key in keys[table] ?? [] {
                guard !key.columns.isEmpty, key.columns.count == key.referencedColumns.count, !key.referencedTable.isEmpty else { continue }
                let referencedDatabase = key.referencedSchema.isEmpty ? database : key.referencedSchema
                relationships.append(SchemaRelationship(from: TableKey(database: database, table: table), fromColumns: key.columns,
                                                        to: TableKey(database: referencedDatabase, table: key.referencedTable),
                                                        toColumns: key.referencedColumns, confidence: 100))
            }
        }
        return relationships
    }

    /// What the knowledge base says about joins, without what is rejected, lineage, below `minimumConfidence`, or about
    /// tables and columns that are gone.
    public static func known(_ knowledge: DatabaseKnowledge) -> [SchemaRelationship] {
        let tables = Dictionary(knowledge.tables.map { ($0.name, $0) }, uniquingKeysWith: { (first: TableFacts, _: TableFacts) -> TableFacts in first })
        func exists(_ end: Relationship.End) -> Bool {
            guard end.database == nil else { return true }
            guard let table = tables[end.table], table.state != .dropped else { return false }
            return end.columns.allSatisfy { table.column(named: $0) != nil }
        }
        var relationships: [SchemaRelationship] = []
        for relationship in knowledge.relationships where relationship.kind != .lineage && !KnowledgeRules.isRejected(relationship) {
            let (from, to) = (relationship.from, relationship.to)
            guard !from.columns.isEmpty, from.columns.count == to.columns.count, exists(from), exists(to) else { continue }
            let confidence = RelationshipConfidence.score(relationship)
            guard confidence >= minimumConfidence else { continue }
            relationships.append(SchemaRelationship(from: key(from, in: knowledge), fromColumns: from.columns, to: key(to, in: knowledge),
                                                    toColumns: to.columns, confidence: confidence))
        }
        return relationships
    }

    private static func key(_ end: Relationship.End, in knowledge: DatabaseKnowledge) -> TableKey {
        TableKey(database: end.database ?? knowledge.key.database, table: end.table)
    }

    /// Every relationship under both of its tables, the most certain first. The same columns joined by several sources
    /// are one relationship, the most certain one's. The result does not depend on the order of `sets`.
    public static func index(_ sets: [[SchemaRelationship]]) -> [TableKey: [SchemaRelationship]] {
        var strongest: [Pairing: Ranked] = [:]
        for relationship in sets.joined() {
            let pairing = Pairing(relationship)
            let ranked = Ranked(relationship)
            if let existing = strongest[pairing], !(ranked < existing) { continue }
            strongest[pairing] = ranked
        }
        var index: [TableKey: [SchemaRelationship]] = [:]
        for ranked in strongest.values.sorted() {
            let relationship = ranked.relationship
            index[relationship.from, default: []].append(relationship)
            if relationship.to != relationship.from { index[relationship.to, default: []].append(relationship) }
        }
        return index
    }

    /// A total order: the more certain first, then by names, so nothing depends on where a relationship came from. The
    /// names are joined once: a table that many others refer to has many equally certain relationships.
    private struct Ranked: Comparable {
        let relationship: SchemaRelationship
        private let names: String

        init(_ relationship: SchemaRelationship) {
            self.relationship = relationship
            let from: [String] = [relationship.from.description] + relationship.fromColumns
            let to: [String] = [relationship.to.description] + relationship.toColumns
            names = (from + to).joined(separator: "\u{1F}")
        }

        static func == (left: Ranked, right: Ranked) -> Bool {
            left.relationship.confidence == right.relationship.confidence && left.names == right.names
        }

        static func < (left: Ranked, right: Ranked) -> Bool {
            let (leftConfidence, rightConfidence) = (left.relationship.confidence, right.relationship.confidence)
            return leftConfidence != rightConfidence ? leftConfidence > rightConfidence : left.names < right.names
        }
    }

    /// Two tables and the columns that meet, whichever way round and in whichever order they are written.
    private struct Pairing: Hashable {
        let first: TableKey
        let second: TableKey
        let columns: [String]

        init(_ relationship: SchemaRelationship) {
            let forward = Self.pairs(relationship.fromColumns, relationship.toColumns)
            let backward = Self.pairs(relationship.toColumns, relationship.fromColumns)
            let (from, to) = (relationship.from, relationship.to)
            let fromName = from.description
            let toName = to.description
            let swaps = fromName == toName ? backward.lexicographicallyPrecedes(forward) : toName < fromName
            first = swaps ? to : from
            second = swaps ? from : to
            columns = swaps ? backward : forward
        }

        private static func pairs(_ left: [String], _ right: [String]) -> [String] {
            zip(left, right).map { (pair: (String, String)) -> String in pair.0.lowercased() + "\u{1F}" + pair.1.lowercased() }.sorted()
        }
    }
}

/// The relationships read from one database's knowledge file, and which file that was.
public struct KnownRelationships: Sendable, Equatable {
    /// Tells whether the file was replaced; `nil` in `file` when there was none.
    public struct FileStamp: Sendable, Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }

    public let file: FileStamp?
    public let relationships: [SchemaRelationship]

    public init(file: FileStamp?, relationships: [SchemaRelationship]) {
        self.file = file
        self.relationships = relationships
    }
}

extension KnowledgeStore {
    /// What the knowledge base says about joins in `key`'s database; `nil` when its file is still the one `previous` was
    /// read from. A file that cannot be read says nothing until it changes. Reads the disk: not for the main actor.
    public func knownRelationships(of key: DatabaseKey, unless previous: KnownRelationships?) -> KnownRelationships? {
        let file = fileStamp(databaseURL(key))
        if let previous, previous.file == file { return nil }
        guard file != nil, let knowledge = try? database(key) else { return KnownRelationships(file: file, relationships: []) }
        return KnownRelationships(file: file, relationships: SchemaRelationships.known(knowledge))
    }

    private func fileStamp(_ url: URL) -> KnownRelationships.FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return KnownRelationships.FileStamp(inode: inode, size: size, modified: modified)
    }
}

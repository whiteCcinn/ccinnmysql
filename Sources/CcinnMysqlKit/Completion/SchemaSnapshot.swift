import Foundation
import MySQLKit

/// Case-insensitive `database.table` key.
public struct TableKey: Hashable, Sendable, CustomStringConvertible {
    public let database: String
    public let table: String

    public init(database: String, table: String) {
        self.database = database.lowercased()
        self.table = table.lowercased()
    }

    public var description: String { "\(database).\(table)" }
}

/// What completion knows about the schema. Built by the app from lazily loaded metadata; immutable,
/// so completion runs off the main actor without locks.
public struct SchemaSnapshot: Sendable {
    public struct ObjectEntry: Sendable, Hashable {
        public let name: String
        public let kind: ObjectKind
        /// The object's comment, shown with the selected suggestion.
        public let comment: String?

        public init(name: String, kind: ObjectKind, comment: String? = nil) {
            self.name = name
            self.kind = kind
            self.comment = comment
        }
    }

    public var currentDatabase: String?
    public var databases: [String]
    /// Per database (keys lower-cased); a database without one has not loaded.
    public var indexes: [String: SchemaIndex]
    public var columnsByTable: [TableKey: [ColumnInfo]]
    /// How tables join, under both tables.
    public var relationshipsByTable: [TableKey: [SchemaRelationship]]

    public init(currentDatabase: String? = nil, databases: [String] = [], objectsByDatabase: [String: [ObjectEntry]] = [:],
                columnsByTable: [TableKey: [ColumnInfo]] = [:], relationshipsByTable: [TableKey: [SchemaRelationship]] = [:]) {
        self.currentDatabase = currentDatabase
        self.databases = databases
        indexes = Dictionary(objectsByDatabase.map { ($0.key.lowercased(), SchemaIndex(database: $0.key, objects: $0.value)) },
                             uniquingKeysWith: { $1 })
        self.columnsByTable = columnsByTable
        self.relationshipsByTable = relationshipsByTable
    }

    /// From indexes built when each database loaded (keys lower-cased).
    public init(currentDatabase: String?, databases: [String], indexes: [String: SchemaIndex],
                columnsByTable: [TableKey: [ColumnInfo]], relationshipsByTable: [TableKey: [SchemaRelationship]]) {
        self.currentDatabase = currentDatabase
        self.databases = databases
        self.indexes = indexes
        self.columnsByTable = columnsByTable
        self.relationshipsByTable = relationshipsByTable
    }

    public func objects(in database: String) -> [ObjectEntry]? {
        indexes[database.lowercased()]?.objects
    }

    public func columns(database: String, table: String) -> [ColumnInfo]? {
        columnsByTable[TableKey(database: database, table: table)]
    }

    public func isDatabase(_ name: String) -> Bool {
        databases.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    public func object(named name: String, in database: String) -> ObjectEntry? {
        indexes[database.lowercased()]?.object(named: name)
    }

    /// The index of the current database, if it has loaded.
    var currentIndex: SchemaIndex? { currentDatabase.flatMap { indexes[$0.lowercased()] } }
}

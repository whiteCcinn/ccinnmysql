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

        public init(name: String, kind: ObjectKind) {
            self.name = name
            self.kind = kind
        }
    }

    public var currentDatabase: String?
    public var databases: [String]
    /// Objects per database (keys lower-cased).
    public var objectsByDatabase: [String: [ObjectEntry]]
    public var columnsByTable: [TableKey: [ColumnInfo]]
    /// How tables join, under both tables.
    public var relationshipsByTable: [TableKey: [SchemaRelationship]]

    public init(currentDatabase: String? = nil, databases: [String] = [], objectsByDatabase: [String: [ObjectEntry]] = [:],
                columnsByTable: [TableKey: [ColumnInfo]] = [:], relationshipsByTable: [TableKey: [SchemaRelationship]] = [:]) {
        self.currentDatabase = currentDatabase
        self.databases = databases
        self.objectsByDatabase = Dictionary(objectsByDatabase.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
        self.columnsByTable = columnsByTable
        self.relationshipsByTable = relationshipsByTable
    }

    public func objects(in database: String) -> [ObjectEntry]? {
        objectsByDatabase[database.lowercased()]
    }

    public func columns(database: String, table: String) -> [ColumnInfo]? {
        columnsByTable[TableKey(database: database, table: table)]
    }

    public func isDatabase(_ name: String) -> Bool {
        databases.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    public func object(named name: String, in database: String) -> ObjectEntry? {
        objects(in: database)?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }
}

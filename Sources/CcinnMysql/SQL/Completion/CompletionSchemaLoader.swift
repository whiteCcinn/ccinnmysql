import CcinnMysqlKit
import Foundation
import MySQLKit

/// Where the completion schema comes from: the server and the knowledge base, or a test.
struct CompletionSchemaLoader: Sendable {
    /// The columns of `tables`, by table, both as the server spells them. A table missing from the answer does not exist.
    var columns: @Sendable (_ database: String, _ tables: [String]) async throws -> [String: [ColumnInfo]]
    /// Declared foreign keys of a database (of `tables` only, when given), by referencing table.
    var foreignKeys: @Sendable (_ database: String, _ tables: [String]?) async throws -> [String: [ForeignKeyInfo]]
    /// What the knowledge base says about joins in a database; `nil` when that is still `previous`.
    var knownRelationships: @Sendable (_ database: String, _ previous: KnownRelationships?) async -> KnownRelationships?
    /// The server reads table files to answer metadata queries: the background loads pause between queries.
    var opensTableFiles: Bool
    /// `orders` and `Orders` are two tables (lower_case_table_names=0): the server must be asked with its own spelling.
    var namesAreCaseSensitive: Bool

    init(columns: @escaping @Sendable (String, [String]) async throws -> [String: [ColumnInfo]],
         foreignKeys: @escaping @Sendable (String, [String]?) async throws -> [String: [ForeignKeyInfo]],
         knownRelationships: @escaping @Sendable (String, KnownRelationships?) async -> KnownRelationships?,
         opensTableFiles: Bool, namesAreCaseSensitive: Bool) {
        self.columns = columns
        self.foreignKeys = foreignKeys
        self.knownRelationships = knownRelationships
        self.opensTableFiles = opensTableFiles
        self.namesAreCaseSensitive = namesAreCaseSensitive
    }

    /// Reads through `client`'s pool and the knowledge base of `profile`'s server.
    init(client: MySQLClient, profile: ConnectionProfile, knowledge: KnowledgeStore = KnowledgeStore()) {
        let cluster = ClusterKey(profile: profile)
        self.init(columns: { database, tables in
            try await client.columnsByTable(schema: database, tables: tables)
        }, foreignKeys: { database, tables in
            try await client.foreignKeysByTable(schema: database, tables: tables)
        }, knownRelationships: { database, previous in
            let key = DatabaseKey(cluster: cluster, catalog: "def", database: database)
            return await Task.detached(priority: .utility) { knowledge.knownRelationships(of: key, unless: previous) }.value
        }, opensTableFiles: client.serverInfo.informationSchemaOpensTables, namesAreCaseSensitive: (client.serverInfo.lowerCaseTableNames ?? 0) == 0)
    }
}

/// One database's objects, prepared for completion once per load. Building it costs the number of objects: not for the
/// main actor.
struct CompletionObjectList: Sendable {
    let index: SchemaIndex
    /// Tables and views.
    let relationCount: Int
    /// By lower-cased name, where several tables' names differ only by letter case.
    private let spellings: [String: [String]]

    init(database: String, objects: [DatabaseObject]) {
        index = SchemaIndex(database: database, objects: objects.map { (object: DatabaseObject) -> SchemaSnapshot.ObjectEntry in
            SchemaSnapshot.ObjectEntry(name: object.name, kind: object.kind, comment: object.comment)
        })
        let relations = objects.filter { $0.kind == .table || $0.kind == .view }.map(\.name)
        relationCount = relations.count
        spellings = Dictionary(grouping: relations) { $0.lowercased() }.filter { $0.value.count > 1 }
    }

    var database: String { index.database }

    /// The tables `name` (any letter case) may mean, as the server spells them; `name` itself when none is listed.
    func tableNames(matching name: String) -> [String] {
        if let several = spellings[name.lowercased()] { return several }
        return [index.object(named: name)?.name ?? name]
    }
}

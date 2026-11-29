import CcinnMysqlKit
import Foundation
import Testing
@testable import MySQLKit

/// The metadata queries completion loads its schema with.
@Suite("Completion schema against real servers", .enabled(if: IntegrationEnvironment.isEnabled), .serialized)
struct CompletionSchemaIntegrationTests {
    typealias Target = IntegrationEnvironment.Target

    private static let first = "ccinn_completion_a"
    private static let second = "ccinn_completion_b"

    /// The composite key lists its columns in another order than the table: positions, not column order, must pair them.
    private static var schema: [String] {
        let customers: String = """
            CREATE TABLE \(first).customers (region INT NOT NULL, id INT NOT NULL, lead_id INT, parent_id INT, parent_region INT, \
            PRIMARY KEY (id, region), CONSTRAINT fk_lead FOREIGN KEY (lead_id) REFERENCES \(second).leads (id), \
            CONSTRAINT fk_parent FOREIGN KEY (parent_id, parent_region) REFERENCES \(first).customers (id, region)) ENGINE=InnoDB
            """
        let orders: String = """
            CREATE TABLE \(first).orders (id INT PRIMARY KEY, customer_region INT, customer_id INT, \
            CONSTRAINT fk_customer FOREIGN KEY (customer_id, customer_region) REFERENCES \(first).customers (id, region)) ENGINE=InnoDB
            """
        let visits: String = """
            CREATE TABLE \(second).visits (id INT PRIMARY KEY, lead_id INT, \
            CONSTRAINT fk_visit FOREIGN KEY (lead_id) REFERENCES \(second).leads (id)) ENGINE=InnoDB
            """
        let leads: String = "CREATE TABLE \(second).leads (id INT PRIMARY KEY) ENGINE=InnoDB"
        return ["CREATE DATABASE \(first)", "CREATE DATABASE \(second)", leads, customers, orders, visits]
    }

    /// Two databases with a composite key, a key into the other database and a table related to itself.
    private func withSchema(_ target: Target, _ body: (MySQLClient) async throws -> Void) async throws {
        let client = try await MySQLClient.connect(IntegrationEnvironment.rootConfiguration(target), poolSize: 4)
        func run(_ statements: [String]) async throws { for sql in statements { _ = try await client.execute(sql) } }
        let drops: [String] = ["DROP DATABASE IF EXISTS \(Self.first)", "DROP DATABASE IF EXISTS \(Self.second)"]
        do {
            try await run(drops)
            try await run(Self.schema)
            try await body(client)
        } catch {
            try? await run(drops)
            await client.close()
            throw error
        }
        try await run(drops)
        await client.close()
    }

    @Test(arguments: IntegrationEnvironment.targets)
    func foreignKeysOfOneDatabaseInOneQuery(target: Target) async throws {
        try await withSchema(target) { client in
            let keys = try await client.foreignKeysByTable(schema: Self.first)
            #expect(Set(keys.keys) == ["customers", "orders"], "only this database's tables")
            let orders = try #require(keys["orders"]?.first)
            #expect(orders.columns == ["customer_id", "customer_region"], "in key order")
            #expect(orders.referencedColumns == ["id", "region"])
            let lead = try #require(keys["customers"]?.first { $0.name == "fk_lead" })
            #expect(lead.referencedSchema == Self.second)
            #expect(try await client.foreignKeysByTable(schema: Self.first, tables: ["orders"]).keys.sorted() == ["orders"])
            #expect(try await client.foreignKeysByTable(schema: Self.first, tables: []).isEmpty)
            #expect(try await client.foreignKeysByTable(schema: Self.first, tables: ["no'where"]).isEmpty)
            #expect(try await client.foreignKeysByTable(schema: "ccinn_nowhere").isEmpty)

            let index = SchemaRelationships.index([SchemaRelationships.declared(keys, database: Self.first)])
            let customers = TableKey(database: Self.first, table: "customers")
            #expect(index[customers]?.count == 3, "to leads, to itself, from orders")
            #expect(index[TableKey(database: Self.second, table: "leads")]?.count == 1)
            #expect(index[TableKey(database: Self.first, table: "orders")]?.first?.confidence == 100)
        }
    }

    @Test(arguments: IntegrationEnvironment.targets)
    func columnsAreAskedForWithTheServersOwnSpelling(target: Target) async throws {
        try await withSchema(target) { client in
            guard client.serverInfo.lowerCaseTableNames == 0 else { return }
            _ = try await client.execute("CREATE TABLE \(Self.first).`Mixed` (id INT, note TEXT)")
            _ = try await client.execute("CREATE TABLE \(Self.first).`mixed` (id INT, other INT)")
            // MariaDB answers `IN ('Mixed', 'mixed')` with one of the two tables; asked one by one, it finds both.
            var columns: [String: [ColumnInfo]] = [:]
            for names in client.serverInfo.isMariaDB ? [["Mixed"], ["mixed"]] : [["Mixed", "mixed"]] {
                columns.merge(try await client.columnsByTable(schema: Self.first, tables: names)) { _, new in new }
            }
            #expect(columns["Mixed"]?.map(\.name) == ["id", "note"])
            #expect(columns["mixed"]?.map(\.name) == ["id", "other"])
            let byKey = SchemaColumnCache.byKey(columns, database: Self.first) { _ in "Mixed" }
            #expect(byKey[TableKey(database: Self.first, table: "mixed")]?.map(\.name) == ["id", "note", "other"])
        }
    }

    @Test(arguments: IntegrationEnvironment.targets)
    func aTableDroppedSinceTheListLoadedIsAbsentNotAnError(target: Target) async throws {
        try await withSchema(target) { client in
            _ = try await client.execute("DROP TABLE \(Self.first).orders")
            let columns = try await client.columnsByTable(schema: Self.first, tables: ["orders", "customers"])
            #expect(Set(columns.keys) == ["customers"])
        }
    }
}

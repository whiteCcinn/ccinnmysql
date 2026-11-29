import CcinnMysqlKit
import Foundation
@testable import MySQLKit
import MySQLWire
import os
import Testing
@testable import CcinnMysql

/// An in-memory server whose databases and tables the test changes; object lists of chosen databases can be held back.
private final class SchemaScript: Sendable {
    private struct State {
        var tables: [String: [String]] = [:]
        var delays: [String: Double] = [:]
        var tableQueries: [String] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ tables: [String: [String]]) {
        state = OSAllocatedUnfairLock(initialState: State(tables: tables))
    }

    func set(_ database: String, _ tables: [String]?) { state.withLock { $0.tables[database] = tables } }
    /// The answers for `database` arrive this late, as the server was when it was asked.
    func delay(_ database: String, _ seconds: Double?) { state.withLock { $0.delays[database] = seconds } }
    func queries(of database: String) -> Int { state.withLock { $0.tableQueries.filter { $0 == database }.count } }

    func reply(_ sql: String) -> FakeMySQLServer.Reply {
        if sql.contains("information_schema.SCHEMATA") {
            let names = state.withLock { $0.tables.keys.sorted() }
            return .packets(FakeMySQLServer.resultSet([("SCHEMA_NAME", .varString)], names.map { [$0] }))
        }
        guard sql.contains("information_schema.TABLES"), let database = sql.components(separatedBy: "TABLE_SCHEMA = '").last?.components(separatedBy: "'").first else {
            return .packets(FakeMySQLServer.resultSet([("v", .varString)], []))
        }
        let (tables, delay) = state.withLock { state -> ([String], Double?) in
            state.tableQueries.append(database)
            return (state.tables[database] ?? [], state.delays[database])
        }
        let answer = FakeMySQLServer.resultSet([("TABLE_NAME", .varString), ("TABLE_TYPE", .varString)], tables.map { [$0, "BASE TABLE"] })
        return delay.map { .delayed(answer, seconds: $0) } ?? .packets(answer)
    }
}

/// The sidebar's lists and what completion knows of them, on one connection.
@Suite("Workspace schema", .serialized)
@MainActor
struct WorkspaceSchemaTests {
    private func workspace(_ script: SchemaScript) async throws -> WorkspaceModel {
        let cluster = FakeCluster { script.reply($0) }
        let configuration = ConnectionConfiguration(endpoint: Endpoint(host: "fake"), username: "root", connectTimeout: 10)
        let client = try await MySQLClient.connect(configuration, poolSize: 4, transportFactory: cluster.transportFactory)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ccinn-schema-\(UUID().uuidString)", isDirectory: true)
        return WorkspaceModel(profile: ConnectionProfile(name: "schema"), client: client, historyDirectory: directory, knowledge: KnowledgeStore(directory: directory))
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private func settle() async {
        for _ in 0..<60 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func listed(_ workspace: WorkspaceModel, _ database: String) -> [String]? {
        workspace.completionSchema.snapshot(currentDatabase: "shop").objects(in: database)?.map(\.name).sorted()
    }

    private func change(_ workspace: WorkspaceModel, _ sql: String) {
        workspace.schemaDidChange(after: sql, currentDatabase: "shop", mode: .standard)
    }

    @Test func aDatabaseDroppedAndCreatedByRunAllHasItsNewTables() async throws {
        let script = SchemaScript(["shop": ["orders"], "zoo": ["lions"]])
        let workspace = try await workspace(script)
        await workspace.reloadDatabases()
        _ = await workspace.awaitObjects(database: "zoo")
        #expect(listed(workspace, "zoo") == ["lions"])
        script.set("zoo", nil)
        change(workspace, "DROP DATABASE zoo")
        script.set("zoo", [])
        change(workspace, "CREATE DATABASE zoo")
        script.set("zoo", ["tigers"])
        change(workspace, "CREATE TABLE zoo.tigers (id INT)")
        #expect(await eventually { listed(workspace, "zoo") == ["tigers"] })
        await settle()
        #expect(listed(workspace, "zoo") == ["tigers"])
        #expect(workspace.objects(in: "zoo")?.map(\.name) == ["tigers"], "the sidebar's too")
        workspace.shutdown()
    }

    // The list of a database that is gone arrives late, then the database is there again.
    @Test func aLateListOfADroppedDatabaseIsNotKept() async throws {
        let script = SchemaScript(["shop": ["orders"], "zoo": []])
        let workspace = try await workspace(script)
        await workspace.reloadDatabases()
        script.delay("zoo", 0.3)
        workspace.loadObjects(database: "zoo", force: true)
        #expect(await eventually { script.queries(of: "zoo") == 1 })
        script.set("zoo", nil)
        await workspace.reloadDatabases()
        await settle()
        #expect(listed(workspace, "zoo") == nil)
        #expect(workspace.databaseStates["zoo"] == nil)
        script.delay("zoo", nil)
        script.set("zoo", ["tigers"])
        await workspace.reloadDatabases()
        await workspace.completionSchema.load(columns: [], databases: ["zoo"], in: "shop").value
        #expect(listed(workspace, "zoo") == ["tigers"])
        workspace.shutdown()
    }

    @Test func aDatabaseThatDisappearsLeavesTheSidebarsCacheToo() async throws {
        let script = SchemaScript(["shop": ["orders"], "zoo": ["lions"]])
        let workspace = try await workspace(script)
        await workspace.reloadDatabases()
        workspace.setExpanded("zoo", true)
        #expect(await eventually { workspace.objects(in: "zoo")?.count == 1 })
        script.set("zoo", nil)
        await workspace.reloadDatabases()
        #expect(workspace.objects(in: "zoo") == nil)
        #expect(listed(workspace, "zoo") == nil && listed(workspace, "shop") == ["orders"])
        script.set("zoo", ["tigers"])
        await workspace.reloadDatabases()
        #expect(await eventually { workspace.objects(in: "zoo")?.map(\.name) == ["tigers"] }, "still expanded: shown as it is now")
        workspace.shutdown()
    }
}

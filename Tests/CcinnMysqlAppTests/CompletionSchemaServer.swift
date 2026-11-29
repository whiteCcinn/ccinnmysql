import CcinnMysqlKit
import Foundation
import MySQLKit
@testable import CcinnMysql

func column(_ name: String, _ ordinal: Int = 1) -> ColumnInfo {
    ColumnInfo(name: name, ordinal: ordinal, dataType: "int", columnType: "int", isNullable: true)
}

/// A scripted server for the completion schema: what it answers, what it refuses, and when. Records every query.
actor CompletionSchemaServer {
    struct ColumnQuery: Equatable {
        let database: String
        let tables: [String]
    }

    /// Columns per table and database, spelled as the server spells them.
    var tables: [String: [String: [ColumnInfo]]] = [:]
    var keys: [String: [String: [ForeignKeyInfo]]] = [:]
    var known = KnownRelationships(file: nil, relationships: [])
    private(set) var columnQueries: [ColumnQuery] = []
    private(set) var foreignKeyQueries: [(database: String, tables: [String]?)] = []
    private(set) var knowledgeReads = 0
    private(set) var pauses: [Duration] = []
    private(set) var columnQueriesInFlight = 0
    private(set) var mostColumnQueriesInFlight = 0
    private var columnError: (any Error)?
    private var refused: (@Sendable (ColumnQuery) -> Bool)?
    private var foreignKeyError: (any Error)?
    /// A cancelled query's answer arrives all the same: it was already on its way.
    private var answersCancelledQueries = false
    private var holds: (@Sendable (ColumnQuery) -> Bool)?
    private var held: [(id: Int, query: ColumnQuery, gate: CheckedContinuation<Void, Never>)] = []
    private var heldCount = 0
    /// Queries whose caller gave up while they were held.
    private(set) var cancelledQueries = 0
    /// Gates nobody opened in time: the test that waits behind one fails instead of hanging.
    private(set) var expiredGates = 0
    private static let gateLifetime = Duration.seconds(20)

    init(tables: [String: [String: [ColumnInfo]]] = [:]) {
        self.tables = tables
    }

    /// `count` tables `t0`, `t1`, … with one column `id`.
    static func numbered(_ count: Int) -> [String: [ColumnInfo]] {
        var tables: [String: [ColumnInfo]] = [:]
        for index in 0..<count { tables["t\(index)"] = [column("id")] }
        return tables
    }

    func set(_ table: String, _ columns: [ColumnInfo]?, in database: String) { tables[database, default: [:]][table] = columns }
    func setKeys(_ keys: [String: [ForeignKeyInfo]], in database: String) { self.keys[database] = keys }
    func setKnown(_ known: KnownRelationships) { self.known = known }
    func refuseColumns(_ error: (any Error)?) { columnError = error }
    /// Refuses the column queries that match, whatever else it answers.
    func refuseColumns(of matching: @escaping @Sendable (ColumnQuery) -> Bool) { refused = matching }
    func refuseForeignKeys(_ error: (any Error)?) { foreignKeyError = error }
    /// Column queries that match wait for `release`.
    func hold(_ matching: @escaping @Sendable (ColumnQuery) -> Bool = { _ in true }) { holds = matching }
    func stopHolding() { holds = nil }
    func answerCancelledQueries() { answersCancelledQueries = true }

    var heldQueries: [ColumnQuery] { held.map(\.query) }

    /// Lets every held query go on (the server answers with what it has then).
    func release() {
        let waiting = held
        held = []
        for query in waiting { query.gate.resume() }
    }

    func releaseFirst() {
        guard !held.isEmpty else { return }
        held.removeFirst().gate.resume()
    }

    func columns(_ database: String, _ wanted: [String]) async throws -> [String: [ColumnInfo]] {
        let query = ColumnQuery(database: database, tables: wanted)
        columnQueries.append(query)
        columnQueriesInFlight += 1
        mostColumnQueriesInFlight = max(mostColumnQueriesInFlight, columnQueriesInFlight)
        defer { columnQueriesInFlight -= 1 }
        // A real server reads the schema when the query runs, not when its answer arrives.
        let known = tables[database] ?? [:]
        var answer: [String: [ColumnInfo]] = [:]
        for table in wanted { answer[table] = known[table] }
        let error: (any Error)? = refused?(query) == true ? MySQLError(.server, "View definition is invalid", code: 1356) : columnError
        if holds?(query) == true { await waitAtGate(query) }
        if Task.isCancelled, !answersCancelledQueries { throw MySQLError.cancelled() }
        if let error { throw error }
        return answer
    }

    private func waitAtGate(_ query: ColumnQuery) async {
        heldCount += 1
        let id = heldCount
        await withCheckedContinuation { gate in
            held.append((id, query, gate))
            Task { [weak self] in
                try? await Task.sleep(for: Self.gateLifetime)
                await self?.expireGate(id)
            }
        }
        if Task.isCancelled { cancelledQueries += 1 }
    }

    private func expireGate(_ id: Int) {
        guard let index = held.firstIndex(where: { $0.id == id }) else { return }
        expiredGates += 1
        held.remove(at: index).gate.resume()
    }

    func foreignKeys(_ database: String, _ wanted: [String]?) async throws -> [String: [ForeignKeyInfo]] {
        foreignKeyQueries.append((database, wanted))
        if let foreignKeyError { throw foreignKeyError }
        return keys[database] ?? [:]
    }

    func knownRelationships(_ previous: KnownRelationships?) -> KnownRelationships? {
        knowledgeReads += 1
        return previous == known ? nil : known
    }

    func didPause(_ duration: Duration) { pauses.append(duration) }

    nonisolated func loader(opensTableFiles: Bool = false, namesAreCaseSensitive: Bool = false) -> CompletionSchemaLoader {
        CompletionSchemaLoader(columns: { try await self.columns($0, $1) }, foreignKeys: { try await self.foreignKeys($0, $1) },
                               knownRelationships: { await self.knownRelationships($1) }, opensTableFiles: opensTableFiles,
                               namesAreCaseSensitive: namesAreCaseSensitive)
    }
}

/// Stands between the completion schema and `SchemaIndex.prepareColumns`: records what is prepared and where, and can
/// make it wait.
actor PreparationGate {
    struct Call: Equatable {
        let database: String
        let tables: [String]
    }

    private(set) var calls: [Call] = []
    private(set) var ranOnTheMainThread = false
    private(set) var expired = 0
    private var holds: (@Sendable (Call) -> Bool)?
    private var waiting: [(id: Int, gate: CheckedContinuation<Void, Never>)] = []

    var held: Int { waiting.count }

    func hold(_ matching: @escaping @Sendable (Call) -> Bool = { _ in true }) { holds = matching }

    func release() {
        holds = nil
        let open = waiting
        waiting = []
        for entry in open { entry.gate.resume() }
    }

    nonisolated var preparation: CompletionSchemaStore.Preparation {
        { columns, index in
            let isMain = pthread_main_np() != 0
            await self.arrive(Call(database: index.database, tables: columns.keys.filter { $0.database == index.database.lowercased() }.map(\.table).sorted()),
                              isMain: isMain)
            index.prepareColumns(columns)
        }
    }

    private func arrive(_ call: Call, isMain: Bool) async {
        calls.append(call)
        if isMain { ranOnTheMainThread = true }
        guard holds?(call) == true else { return }
        let id = calls.count
        await withCheckedContinuation { gate in
            waiting.append((id, gate))
            // A gate nobody opens opens itself: the test fails instead of hanging.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                await self?.expire(id)
            }
        }
    }

    private func expire(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        expired += 1
        waiting.remove(at: index).gate.resume()
    }
}

/// A completion schema on a scripted server, with a clock the test moves and object lists it hands over itself.
@MainActor
final class CompletionSchemaHarness {
    let server: CompletionSchemaServer
    let store: CompletionSchemaStore
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    /// What `loadObjectList` finds, per database; a database without an entry fails to load.
    var objectLists: [String: [DatabaseObject]] = [:]
    /// Why a list without an entry fails.
    var listError: any Error = MySQLError(.server, "denied", code: 1044)
    private(set) var listLoads: [String] = []

    init(_ server: CompletionSchemaServer, opensTableFiles: Bool = false, namesAreCaseSensitive: Bool = false,
         prepare: CompletionSchemaStore.Preparation? = nil) {
        self.server = server
        let box = HarnessBox()
        let loader = server.loader(opensTableFiles: opensTableFiles, namesAreCaseSensitive: namesAreCaseSensitive)
        let now: @MainActor () -> Date = { box.harness?.now ?? Date() }
        let pause: @Sendable (Duration) async -> Void = { await server.didPause($0) }
        if let prepare {
            store = CompletionSchemaStore(loader: loader, now: now, pause: pause, prepare: prepare)
        } else {
            store = CompletionSchemaStore(loader: loader, now: now, pause: pause)
        }
        box.harness = self
        store.loadObjectList = { [weak self] database, _ in await self?.loadList(database) }
    }

    private final class HarnessBox {
        weak var harness: CompletionSchemaHarness?
    }

    static func tables(_ names: [String], in database: String) -> [DatabaseObject] {
        names.map { DatabaseObject(schema: database, name: $0, kind: .table) }
    }

    func add(_ kind: ObjectKind, _ name: String, in database: String) {
        objectLists[database, default: []].append(DatabaseObject(schema: database, name: name, kind: kind))
    }

    func list(_ names: [String], in database: String) {
        objectLists[database] = Self.tables(names, in: database)
    }

    /// As WorkspaceModel does after it read a database's objects.
    func publish(_ database: String) {
        store.objectsDidLoad(CompletionObjectList(database: database, objects: objectLists[database] ?? []))
    }

    private func loadList(_ database: String) async {
        listLoads.append(database)
        await Task.yield()
        guard let objects = objectLists[database] else { return store.objectsDidFail(database, listError) }
        store.objectsDidLoad(await store.prepareList(of: database, objects: objects))
    }

    func columns(_ database: String, _ table: String) -> [String]? {
        store.snapshot(currentDatabase: database).columns(database: database, table: table)?.map(\.name)
    }

    /// Waits (bounded) until `condition` holds.
    @discardableResult
    func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<4_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Gives everything that could still happen the time to happen.
    func settle() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

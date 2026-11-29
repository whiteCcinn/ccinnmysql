import CcinnMysqlKit
import Foundation
import MySQLKit

/// What completion knows about one connection's schema, and loading it: one prepared index per loaded database, the
/// columns and how tables join. A request takes a snapshot (no copying), reports what it missed (`load`), and is told
/// by `version` whether anything changed since.
///
/// Columns arrive two ways. A request's missing tables load at once, in queries of their own. The database of the SQL
/// tab in front (`focus`) also loads in the background: one query at a time, after any request's, in batches that each
/// change `version` once; it stops on the first error and is tried again later.
@MainActor
final class CompletionSchemaStore {
    /// How often preparing is repeated because what it was for changed meanwhile; the rest is prepared when first listed.
    private static let maxPreparations = 3
    /// How often a request checks for schema older than `SchemaCachePolicy.maxAge`.
    private static let staleCheckInterval: TimeInterval = 30
    /// Pause between background queries on servers that open table files for them.
    private static let tableFilePause = Duration.milliseconds(50)
    /// UTF-16 units read for the names in a text: the editor's, whose tables load first, or a request's.
    private nonisolated static let maxMentionText = 500_000

    private struct LoadedList {
        let id: UInt64
        let objects: CompletionObjectList
        var loadedAt: Date
    }

    private struct RunningLoad {
        let id: UInt64
        let task: Task<Void, Never>
    }

    /// Prepares columns in an index (`SchemaIndex.prepareColumns`), off the main actor.
    typealias Preparation = @Sendable (_ columns: [TableKey: [ColumnInfo]], _ index: SchemaIndex) async -> Void

    /// Loads a database's object list (unless `hasList`; `reload`: even then), hands it to `objectsDidLoad` or
    /// `objectsDidFail`, and returns.
    var loadObjectList: @MainActor (_ database: String, _ reload: Bool) async -> Void = { _, _ in }
    /// Changes whenever a snapshot would.
    private(set) var version: UInt64 = 0

    private let loader: CompletionSchemaLoader
    private let now: @MainActor () -> Date
    private let pause: @Sendable (Duration) async -> Void
    private let prepare: Preparation
    private let relationships: CompletionRelationships
    private var isStopped = false
    private var counter: UInt64 = 0

    private var databases: [String] = []
    /// Databases by lower-cased name; several where names differ only by letter case.
    private var databaseSpellings: [String: [String]] = [:]
    private var lists: [String: LoadedList] = [:]
    private var listFailures: [String: Date] = [:]
    private var columns = SchemaColumnCache()
    /// Requests' loads in flight, by table.
    private var columnLoads: [TableKey: RunningLoad] = [:]
    private var lastStaleCheck = Date.distantPast
    /// Without a current database, until anything changes.
    private var cachedSnapshot: SchemaSnapshot?

    /// What `focus` asked for, and the listed database that is.
    private var focusRequest: String?
    private var focusText = ""
    private var focusMode = SQLLexingMode.standard
    private var focused: String?
    private let background = SerialBackgroundWork()
    private var backgroundFailures: [String: Date] = [:]
    /// The object list (`LoadedList.id`) each database's background load got through.
    private var preloadedLists: [String: UInt64] = [:]

    init(loader: CompletionSchemaLoader, now: @escaping @MainActor () -> Date = { Date() },
         pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         prepare: @escaping Preparation = { $1.prepareColumns($0) }) {
        self.loader = loader
        self.now = now
        self.pause = pause
        self.prepare = prepare
        relationships = CompletionRelationships(loader: loader, now: now)
        relationships.didChange = { [weak self] in self?.schemaChanged() }
    }

    /// The window is closing: nothing loads any more and nothing in flight is kept.
    func stop() {
        isStopped = true
        background.cancel()
        for load in columnLoads.values { load.task.cancel() }
        columnLoads.removeAll()
        relationships.stop()
    }

    // MARK: Reading

    func snapshot(currentDatabase: String?) -> SchemaSnapshot {
        var snapshot = cachedSnapshot ?? makeSnapshot()
        snapshot.currentDatabase = currentDatabase
        if let currentDatabase, let list = lists[currentDatabase] {
            // Where databases differ only by letter case, the one the tab is in wins.
            let key = currentDatabase.lowercased()
            if (databaseSpellings[key]?.count ?? 0) > 1 { snapshot.indexes[key] = list.objects.index }
        }
        return snapshot
    }

    private func makeSnapshot() -> SchemaSnapshot {
        var indexes: [String: SchemaIndex] = [:]
        for database in lists.keys.sorted() where indexes[database.lowercased()] == nil {
            indexes[database.lowercased()] = lists[database]?.objects.index
        }
        let snapshot = SchemaSnapshot(currentDatabase: nil, databases: databases, indexes: indexes, columnsByTable: columns.columns,
                                      relationshipsByTable: relationships.index)
        cachedSnapshot = snapshot
        return snapshot
    }

    private func schemaChanged() {
        cachedSnapshot = nil
        version &+= 1
    }

    // MARK: Databases and object lists

    /// The server's databases. Those gone are forgotten.
    func setDatabases(_ names: [String]) {
        guard !isStopped else { return }
        databases = names
        databaseSpellings = Dictionary(grouping: names) { $0.lowercased() }
        let listed = Set(names)
        lists = lists.filter { listed.contains($0.key) }
        listFailures = listFailures.filter { listed.contains($0.key) }
        preloadedLists = preloadedLists.filter { listed.contains($0.key) }
        cachedSnapshot = nil
        _ = columns.keep(databases: Set(databaseSpellings.keys))
        relationships.keep(databases: listed)
        schemaChanged()
        refocus()
    }

    /// A database's list for `objectsDidLoad`, made off the main actor, with the columns already cached prepared in its
    /// index: those that arrive meanwhile too.
    func prepareList(of database: String, objects: [DatabaseObject]) async -> CompletionObjectList {
        let list = await Task.detached(priority: .userInitiated) { CompletionObjectList(database: database, objects: objects) }.value
        var preparedVersion: UInt64?
        for _ in 0..<Self.maxPreparations where !isStopped && version != preparedVersion && columns.count(in: database) > 0 {
            preparedVersion = version
            await prepare(columns.columns, in: [list.index])
        }
        return list
    }

    func objectsDidLoad(_ objects: CompletionObjectList) {
        guard !isStopped else { return }
        counter &+= 1
        lists[objects.database] = LoadedList(id: counter, objects: objects, loadedAt: now())
        listFailures[objects.database] = nil
        cachedSnapshot = nil
        forgetColumnsNotListed(in: objects)
        schemaChanged()
        if objects.database == focused, mayPreload(objects.database) { startBackground() }
    }

    /// Tables that are gone (dropped elsewhere, or with their database). Not where another database of that name in other
    /// letter case may have them.
    private func forgetColumnsNotListed(in objects: CompletionObjectList) {
        let database = objects.database.lowercased()
        guard databaseSpellings[database]?.count == 1 else { return }
        let gone = columns.columns.keys.filter { $0.database == database && objects.index.object(named: $0.table) == nil }
        if !gone.isEmpty { columns.invalidate(gone) }
    }

    func objectsDidFail(_ database: String) {
        guard !isStopped else { return }
        listFailures[database] = now()
    }

    /// The listed database `name` means: exactly that, or in another letter case.
    private func listedDatabase(_ name: String) -> String? {
        guard let spellings = databaseSpellings[name.lowercased()] else { return nil }
        return spellings.contains(name) ? name : spellings.first
    }

    private func mayLoadList(_ database: String) -> Bool {
        lists[database] == nil && SchemaCachePolicy.mayRetry(failedAt: listFailures[database], now: now())
    }

    // MARK: Loading for a request

    /// Starts loading what a request missed, at once and whether or not anyone waits; the task ends when it is loaded.
    /// Tables and lists that were missing or refused within the last minute are left alone.
    @discardableResult
    func load(columns keys: [TableKey], databases missing: [String]) -> Task<Void, Never> {
        guard !isStopped else { return Task {} }
        var wantedLists = Set(missing.compactMap(listedDatabase).filter(mayLoadList))
        var ready: [TableKey] = []
        var waiting: [TableKey] = []
        for key in keys {
            // A key is lower-cased; only the list knows how a case-sensitive server spells the table.
            let unlisted = loader.namesAreCaseSensitive ? (databaseSpellings[key.database] ?? []).filter(mayLoadList) : []
            if unlisted.isEmpty {
                ready.append(key)
            } else {
                waiting.append(key)
                wantedLists.formUnion(unlisted)
            }
        }
        let loads = startColumnLoads(ready)
        let orderedLists = wantedLists.sorted()
        return Task { [weak self] in
            for database in orderedLists { await self?.loadObjectList(database, false) }
            let late = self?.startColumnLoads(waiting) ?? []
            for load in loads + late { await load.value }
        }
    }

    func hasList(of database: String) -> Bool { lists[database] != nil }

    /// Whether a loaded object list has that table or view.
    func isListed(_ key: TableKey) -> Bool {
        (databaseSpellings[key.database] ?? []).contains { (database: String) -> Bool in
            lists[database]?.objects.index.object(named: key.table) != nil
        }
    }

    private func startColumnLoads(_ keys: [TableKey]) -> [Task<Void, Never>] {
        guard !isStopped else { return [] }
        let moment = now()
        var tasks: [UInt64: Task<Void, Never>] = [:]
        var fresh: [TableKey] = []
        for key in Set(keys) {
            if let running = columnLoads[key] {
                tasks[running.id] = running.task
            } else if columns.needsLoad(key, now: moment) {
                fresh.append(key)
            }
        }
        for group in Dictionary(grouping: fresh, by: \.database).values {
            counter &+= 1
            let id = counter
            let task = Task { [weak self] in
                guard let self else { return }
                await self.loadColumns(group, load: id)
            }
            for key in group { columnLoads[key] = RunningLoad(id: id, task: task) }
            tasks[id] = task
        }
        return Array(tasks.values)
    }

    private func loadColumns(_ keys: [TableKey], load id: UInt64) async {
        defer {
            for key in keys where columnLoads[key]?.id == id { columnLoads[key] = nil }
        }
        let epoch = columns.epoch
        do {
            var found: [TableKey: [ColumnInfo]] = [:]
            for (database, tables) in serverNames(of: keys) {
                let answer = try await loader.columns(database, tables)
                found.merge(byKey(answer, in: database)) { (first: [ColumnInfo], _: [ColumnInfo]) -> [ColumnInfo] in first }
            }
            await prepareAndPublish(found, asked: keys, startedAt: epoch)
        } catch {
            guard !isStopped, !error.isCancellation else { return }
            columns.recordFailure(keys, startedAt: epoch, now: now())
        }
    }

    /// The databases and tables `keys` may mean, as the server spells them.
    private func serverNames(of keys: [TableKey]) -> [(database: String, tables: [String])] {
        var names: [String: Set<String>] = [:]
        for key in keys {
            for database in databaseSpellings[key.database] ?? [key.database] {
                names[database, default: []].formUnion(lists[database]?.objects.tableNames(matching: key.table) ?? [key.table])
            }
        }
        return names.keys.sorted().map { ($0, (names[$0] ?? []).sorted()) }
    }

    private func byKey(_ answer: [String: [ColumnInfo]], in database: String) -> [TableKey: [ColumnInfo]] {
        let index = lists[database]?.objects.index
        return SchemaColumnCache.byKey(answer, database: database) { index?.object(named: $0)?.name }
    }

    /// Prepares loaded columns in the indexes that list them, then publishes them. A list that loads meanwhile brings an
    /// index that has not seen them.
    private func prepareAndPublish(_ found: [TableKey: [ColumnInfo]], asked: [TableKey], startedAt epoch: UInt64) async {
        var prepared: [SchemaIndex] = []
        for _ in 0..<Self.maxPreparations where !isStopped {
            let pending = indexes(listing: found).filter { (index: SchemaIndex) -> Bool in !prepared.contains { $0 === index } }
            guard !pending.isEmpty else { break }
            await prepare(found, in: pending)
            prepared += pending
        }
        publish(found, asked: asked, startedAt: epoch)
    }

    private func indexes(listing found: [TableKey: [ColumnInfo]]) -> [SchemaIndex] {
        let databases = Set(found.keys.map(\.database))
        return databases.flatMap { databaseSpellings[$0] ?? [] }.compactMap { lists[$0]?.objects.index }
    }

    private func prepare(_ columns: [TableKey: [ColumnInfo]], in indexes: [SchemaIndex]) async {
        let prepare = prepare
        // A background batch's with the background load's priority.
        await Task.detached(priority: Task.currentPriority) {
            for index in indexes { await prepare(columns, index) }
        }.value
    }

    private func publish(_ found: [TableKey: [ColumnInfo]], asked: [TableKey], startedAt epoch: UInt64) {
        guard !isStopped else { return }
        // The cached snapshot is one holder of the dictionary of columns. Others may remain, and the write below then
        // copies the dictionary, not the lists in it (some 0.02 ms for 2,000 tables): an index keeps the one of the last
        // request that named no table, and a request or a preparation in flight its own.
        cachedSnapshot = nil
        if columns.store(found, asked: asked, startedAt: epoch, now: now()) { schemaChanged() }
    }

    // MARK: Freshness

    /// A request was made in `currentDatabase`, for `text`: looks after schema that got old. Cheap.
    func requested(in currentDatabase: String?, text: String = "", mode: SQLLexingMode = .standard) {
        guard !isStopped else { return }
        if let focused { relationships.refreshKnown(focused) }
        let moment = now()
        let checksAge = moment.timeIntervalSince(lastStaleCheck) > Self.staleCheckInterval
        if checksAge {
            lastStaleCheck = moment
            reloadOldLists(in: currentDatabase, using: text, mode: mode)
        }
        resumeBackground(checksAge: checksAge)
    }

    /// Old lists of the databases the request's text uses, the current one included.
    private func reloadOldLists(in currentDatabase: String?, using text: String, mode: SQLLexingMode) {
        let moment = now()
        let old = lists.filter { (database: String, list: LoadedList) -> Bool in
            SchemaCachePolicy.isStale(loadedAt: list.loadedAt, now: moment) && SchemaCachePolicy.mayRetry(failedAt: listFailures[database], now: moment)
        }
        guard !old.isEmpty else { return }
        Task { [weak self] in
            let mentioned = await Task.detached(priority: .utility) {
                SQLMentionedNames(sql: text, currentDatabase: currentDatabase, mode: mode, maxLength: Self.maxMentionText).databases
            }.value
            let inUse = Set(mentioned.map { $0.lowercased() })
            for database in old.keys.sorted() where inUse.contains(database.lowercased()) { await self?.loadObjectList(database, true) }
        }
    }

    /// After DDL: the columns of the tables it names are dropped (loads in flight included) and the foreign keys of its
    /// databases are read again. The caller reloads their object lists.
    func schemaDidChange(_ change: SchemaChange) {
        guard !isStopped else { return }
        cachedSnapshot = nil
        for key in change.tables { columnLoads[key] = nil }
        if let dropped = change.droppedDatabase.flatMap(listedDatabase) { forget(dropped) }
        if columns.invalidate(change.tables) { schemaChanged() }
        for database in Set(change.databases.compactMap(listedDatabase)) {
            backgroundFailures[database] = nil
            relationships.reloadDeclared(database, tables: foreignKeyTables(in: database))
        }
    }

    /// A database that was dropped: it may be created again, with other tables.
    private func forget(_ database: String) {
        lists[database] = nil
        listFailures[database] = nil
        preloadedLists[database] = nil
        if databaseSpellings[database.lowercased()]?.count == 1 {
            columns.invalidate(columns.columns.keys.filter { $0.database == database.lowercased() })
        }
        relationships.forget(database)
        schemaChanged()
    }

    /// Everything is loaded again when next needed (Refresh Schemas).
    func reset() {
        guard !isStopped else { return }
        cachedSnapshot = nil
        columns.removeAll()
        columnLoads.removeAll()
        listFailures.removeAll()
        backgroundFailures.removeAll()
        preloadedLists.removeAll()
        lastStaleCheck = .distantPast
        for database in lists.keys { lists[database]?.loadedAt = .distantPast }
        relationships.expire()
        schemaChanged()
        refocus()
    }

    // MARK: Background loading

    /// The database of the SQL tab in front (`nil`: there is no SQL tab) and the text of its editor, whose tables load
    /// first.
    func focus(on database: String?, text: String, mode: SQLLexingMode = .standard) {
        guard !isStopped else { return }
        focusRequest = database
        focusText = text
        focusMode = mode
        refocus()
    }

    private func refocus() {
        var database: String? = focusRequest.flatMap(listedDatabase)
        if let name = database, SchemaInfo(name: name).isSystem { database = nil }
        if database != focused {
            focused = database
            // Its current query finishes and its answer is kept: killing a query costs the server more.
            background.end()
        }
        guard let database else { return }
        if mayLoadList(database) {
            Task { [weak self] in await self?.loadObjectList(database, false) }
        } else {
            resumeBackground(checksAge: true)
        }
    }

    /// Starts what is due: the focused database's load, and columns that got old wherever they are, with or without one.
    private func resumeBackground(checksAge: Bool) {
        guard !background.isRunning else { return }
        let hasOldColumns: Bool = checksAge && !columns.stale(now: now()).isEmpty
        if hasOldColumns || isPreloadDue { startBackground() }
    }

    /// The focused database has a list its load has not got through, or old foreign keys, and no load of it failed within
    /// the last minute.
    private var isPreloadDue: Bool {
        guard let focused, let list = lists[focused], mayPreload(focused) else { return false }
        return preloadedLists[focused] != list.id || relationships.needsDeclared(focused)
    }

    private func mayPreload(_ database: String) -> Bool {
        SchemaCachePolicy.mayRetry(failedAt: backgroundFailures[database], now: now())
    }

    private func startBackground() {
        background.start { [weak self] piece in
            guard let self, !self.isStopped else { return }
            if self.isPreloadDue, let focused = self.focused { await self.preload(focused, piece: piece) }
            await self.reloadOldColumns(piece: piece)
        }
    }

    /// Tables the editor names, the foreign keys, then the other tables.
    private func preload(_ database: String, piece: UInt64) async {
        guard let list = lists[database] else { return }
        relationships.refreshKnown(database)
        let plan = await preloadPlan(of: list)
        do {
            try await loadBatches(plan.named, of: database, piece: piece)
            if relationships.needsDeclared(database), await mayContinue(piece) {
                try await relationships.loadDeclared(database, tables: foreignKeyTables(in: database))
            }
            try await loadBatches(plan.others, of: database, piece: piece)
            if background.isCurrent(piece) { preloadedLists[database] = list.id }
        } catch {
            if !isStopped, !error.isCancellation { backgroundFailures[database] = now() }
        }
    }

    /// Columns older than `SchemaCachePolicy.maxAge`. After a failure what is cached stays, and none of it is asked for
    /// again within a minute.
    private func reloadOldColumns(piece: UInt64) async {
        let old = Array(columns.stale(now: now()))
        let epoch = columns.epoch
        do {
            for (database, tables) in serverNames(of: old) { try await loadBatches(tables, of: database, piece: piece) }
        } catch {
            guard !isStopped, !error.isCancellation else { return }
            columns.recordFailure(columns.stale(now: now()).intersection(old), startedAt: epoch, now: now())
        }
    }

    private func preloadPlan(of list: LoadedList) async -> ColumnPreloadPlan {
        let (index, text, mode, cache, moment) = (list.objects.index, focusText, focusMode, columns, now())
        return await Task.detached(priority: .utility) { () -> ColumnPreloadPlan in
            let mentioned = SQLMentionedNames(sql: text, currentDatabase: index.database, mode: mode, maxLength: Self.maxMentionText)
            let limit = ColumnPreloadPlan.tableLimit - cache.count(in: index.database)
            return ColumnPreloadPlan(index: index, named: mentioned.tables, limit: limit) { !cache.needsLoad($0, now: moment) }
        }.value
    }

    private func loadBatches(_ tables: [String], of database: String, piece: UInt64) async throws {
        for batch in ColumnPreloadPlan.batches(of: tables) {
            guard await mayContinue(piece) else { return }
            try await loadBatch(batch, of: database)
        }
    }

    /// Before each background query: requests' queries go first, and the server gets a moment. `false` once this piece of
    /// work is over.
    private func mayContinue(_ piece: UInt64) async -> Bool {
        if loader.opensTableFiles, background.isCurrent(piece) { await pause(Self.tableFilePause) }
        while background.isCurrent(piece), let load = columnLoads.values.first { await load.task.value }
        return background.isCurrent(piece) && !isStopped
    }

    private func loadBatch(_ tables: [String], of database: String) async throws {
        let objects = lists[database]?.objects
        let spellings = Set(tables.flatMap { objects?.tableNames(matching: $0) ?? [$0] }).sorted()
        let keys = Array(Set(tables.map { TableKey(database: database, table: $0) }))
        let epoch = columns.epoch
        let answer = try await loader.columns(database, spellings)
        await prepareAndPublish(byKey(answer, in: database), asked: keys, startedAt: epoch)
    }

    /// The tables to read foreign keys of; `nil` for all. A large database on a server that opens every table's file for
    /// the question is asked only about as many tables as are preloaded.
    private func foreignKeyTables(in database: String) -> [String]? {
        guard loader.opensTableFiles, let objects = lists[database]?.objects, objects.relationCount > ColumnPreloadPlan.tableLimit else { return nil }
        return ColumnPreloadPlan(index: objects.index, named: [], limit: ColumnPreloadPlan.tableLimit) { _ in false }.others
    }
}

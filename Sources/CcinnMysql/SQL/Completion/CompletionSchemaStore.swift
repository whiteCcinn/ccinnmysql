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

    /// Columns asked of one database, by the keys a snapshot has them under.
    private struct DatabaseTables {
        /// As the server lists it.
        let database: String
        let keys: [TableKey]
        /// Which database of that name it is.
        let listing: Listing
    }

    /// A database that goes and comes back is another one: what was asked of the first says nothing about it.
    private enum Listing: Equatable {
        /// The databases were not known yet.
        case unknown
        /// Not listed: created elsewhere since, perhaps.
        case unlisted
        /// Listed since that many changes of the list.
        case since(UInt64)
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

    private var databases = CompletionDatabaseNames([])
    /// Since which change of the list each database has been in it; `nil` before the first.
    private var listedSince: [String: UInt64]?
    private var lists: [String: LoadedList] = [:]
    private var listFailures: [String: SchemaLoadFailure] = [:]
    /// Under each database's cache name (`CompletionDatabaseNames`).
    private var columns = SchemaColumnCache()
    /// Requests' loads in flight, by table, likewise.
    private var columnLoads: [TableKey: RunningLoad] = [:]
    private var lastStaleCheck = Date.distantPast
    /// Without a current database, until anything changes; per current database where names differ only by letter case.
    private var cachedSnapshot: SchemaSnapshot?
    private var cachedAmbiguousSnapshots: [String: SchemaSnapshot] = [:]

    /// What `focus` asked for, and the listed database that is.
    private var focusRequest: String?
    private var focusText = ""
    private var focusMode = SQLLexingMode.standard
    private var focused: String?
    private let background = SerialBackgroundWork()
    private var backgroundFailures: [String: SchemaLoadFailure] = [:]
    /// Something could not be reached since the last answer.
    private var lostConnection = false
    /// The object list (`LoadedList.id`) each database's background load got through.
    private var preloadedLists: [String: UInt64] = [:]

    init(loader: CompletionSchemaLoader, now: @escaping @MainActor () -> Date = { CompletionClock.now() },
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
        var snapshot = databases.ambiguous.isEmpty ? plainSnapshot() : ambiguousSnapshot(in: currentDatabase)
        snapshot.currentDatabase = currentDatabase
        return snapshot
    }

    /// Shares the cached columns: O(databases) once per change.
    private func plainSnapshot() -> SchemaSnapshot {
        if let cachedSnapshot { return cachedSnapshot }
        let snapshot = makeSnapshot(in: nil, columns: columns.columns)
        cachedSnapshot = snapshot
        return snapshot
    }

    /// Where databases differ only by letter case, a key means the tab's own database, else the first listed: its columns
    /// are put under that key. O(tables) once per change.
    private func ambiguousSnapshot(in currentDatabase: String?) -> SchemaSnapshot {
        let own = currentDatabase ?? ""
        if let cached = cachedAmbiguousSnapshots[own] { return cached }
        var meant: [TableKey: [ColumnInfo]] = [:]
        meant.reserveCapacity(columns.columns.count)
        for (key, list) in columns.columns {
            let database = databases.database(ofCacheName: key.database)
            let name = database.lowercased()
            if databases.meant(by: name, in: currentDatabase) == database { meant[TableKey(database: name, table: key.table)] = list }
        }
        let snapshot = makeSnapshot(in: currentDatabase, columns: meant)
        cachedAmbiguousSnapshots[own] = snapshot
        return snapshot
    }

    private func makeSnapshot(in currentDatabase: String?, columns: [TableKey: [ColumnInfo]]) -> SchemaSnapshot {
        var indexes: [String: SchemaIndex] = [:]
        for (database, list) in lists {
            let name = database.lowercased()
            if databases.meant(by: name, in: currentDatabase) == database || databases.matching(name).isEmpty { indexes[name] = list.objects.index }
        }
        return SchemaSnapshot(currentDatabase: nil, databases: databases.all, indexes: indexes, columnsByTable: columns,
                              relationshipsByTable: relationships.index)
    }

    private func forgetSnapshots() {
        cachedSnapshot = nil
        cachedAmbiguousSnapshots.removeAll()
    }

    private func schemaChanged() {
        forgetSnapshots()
        version &+= 1
    }

    private func listing(of database: String) -> Listing {
        guard let listedSince else { return .unknown }
        return listedSince[database].map(Listing.since) ?? .unlisted
    }

    /// Whether the database `asked` was about is still the one of that name.
    private func isCurrent(_ asked: DatabaseTables) -> Bool {
        asked.listing == .unknown || asked.listing == listing(of: asked.database)
    }

    /// Where the columns of a table of `database` are cached.
    private func cacheKey(_ key: TableKey, in database: String) -> TableKey {
        TableKey(database: databases.cacheName(of: database), table: key.table)
    }

    // MARK: Databases and object lists

    /// The server's databases. Those gone are forgotten, and so are the columns of those whose cache name now belongs to
    /// another.
    func setDatabases(_ names: [String]) {
        guard !isStopped else { return }
        let before = databases
        databases = CompletionDatabaseNames(names)
        counter &+= 1
        let earlier = listedSince ?? [:]
        listedSince = Dictionary(names.map { ($0, earlier[$0] ?? counter) }, uniquingKeysWith: { (first: UInt64, _: UInt64) -> UInt64 in first })
        forgetSnapshots()
        let moved = before.all.filter { databases.cacheName(of: $0) != before.cacheName(of: $0) }.map(before.cacheName)
        columns.invalidate(columns.columns.keys.filter { moved.contains($0.database) })
        _ = columns.keep(databases: databases.cacheNames)
        lists = lists.filter { databases.contains($0.key) }
        listFailures = listFailures.filter { databases.contains($0.key) }
        preloadedLists = preloadedLists.filter { databases.contains($0.key) }
        relationships.keep(databases: Set(names))
        schemaChanged()
        refocus()
    }

    /// A database's list for `objectsDidLoad`, made off the main actor, with the columns already cached prepared in its
    /// index: those that arrive meanwhile too.
    func prepareList(of database: String, objects: [DatabaseObject]) async -> CompletionObjectList {
        let list = await Task.detached(priority: .userInitiated) { CompletionObjectList(database: database, objects: objects) }.value
        var preparedVersion: UInt64?
        for _ in 0..<Self.maxPreparations where !isStopped && version != preparedVersion && columns.count(in: databases.cacheName(of: database)) > 0 {
            preparedVersion = version
            await prepare(cachedColumns(of: database), in: list.index)
        }
        return list
    }

    /// The cached columns, with those of `database` under its tables' own keys.
    private func cachedColumns(of database: String) -> [TableKey: [ColumnInfo]] {
        let cacheName = databases.cacheName(of: database)
        guard cacheName != database.lowercased() else { return columns.columns }
        let own = columns.columns.filter { $0.key.database == cacheName }
        return Dictionary(own.map { (TableKey(database: database, table: $0.key.table), $0.value) }, uniquingKeysWith: { $1 })
    }

    func objectsDidLoad(_ objects: CompletionObjectList) {
        // A list still on its way when its database was dropped says nothing about one created in its place.
        guard !isStopped, databases.all.isEmpty || databases.contains(objects.database) else { return }
        serverAnswered()
        counter &+= 1
        lists[objects.database] = LoadedList(id: counter, objects: objects, loadedAt: now())
        listFailures[objects.database] = nil
        forgetSnapshots()
        forgetColumnsNotListed(in: objects)
        schemaChanged()
        if objects.database == focused, mayPreload(objects.database) { startBackground() }
    }

    /// Tables that are gone: dropped elsewhere, or with their database.
    private func forgetColumnsNotListed(in objects: CompletionObjectList) {
        let cacheName = databases.cacheName(of: objects.database)
        let gone = columns.columns.keys.filter { $0.database == cacheName && objects.relation(named: $0.table) == nil }
        if !gone.isEmpty { columns.invalidate(gone) }
    }

    func objectsDidFail(_ database: String, _ error: any Error) {
        guard !isStopped else { return }
        listFailures[database] = failure(error)
    }

    /// Remembers that a load failed, for the next attempt's time.
    private func failure(_ error: any Error) -> SchemaLoadFailure {
        let failure = SchemaLoadFailure(error.loadFailureReason, at: now())
        if failure.reason == .connection { lostConnection = true }
        return failure
    }

    /// The server answered: nothing that could not be reached has to wait any longer.
    private func serverAnswered() {
        guard lostConnection else { return }
        lostConnection = false
        columns.forgetConnectionFailures()
        relationships.forgetConnectionFailures()
        listFailures = listFailures.filter { $0.value.reason != .connection }
        backgroundFailures = backgroundFailures.filter { $0.value.reason != .connection }
    }

    private func mayLoadList(_ database: String) -> Bool {
        lists[database] == nil && SchemaCachePolicy.mayRetry(listFailures[database], now: now())
    }

    // MARK: Loading for a request

    /// Starts loading what a request in `currentDatabase` missed, at once and whether or not anyone waits; the task ends
    /// when it is loaded. Tables and lists that were missing or refused within the last minute are left alone.
    @discardableResult
    func load(columns keys: [TableKey], databases missing: [String], in currentDatabase: String? = nil) -> Task<Void, Never> {
        guard !isStopped else { return Task {} }
        var wantedLists = Set(missing.compactMap(databases.listed).filter(mayLoadList))
        var ready: [TableKey] = []
        var waiting: [TableKey] = []
        for key in keys {
            // A key is lower-cased; only the list knows how a case-sensitive server spells the table.
            let database = databases.meant(by: key.database, in: currentDatabase)
            if loader.namesAreCaseSensitive, databases.contains(database), mayLoadList(database) {
                waiting.append(key)
                wantedLists.insert(database)
            } else {
                ready.append(key)
            }
        }
        let loads = startColumnLoads(ready, in: currentDatabase)
        let orderedLists = wantedLists.sorted()
        return Task { [weak self] in
            for database in orderedLists { await self?.loadObjectList(database, false) }
            let late = self?.startColumnLoads(waiting, in: currentDatabase) ?? []
            for load in loads + late { await load.value }
        }
    }

    func hasList(of database: String) -> Bool { lists[database] != nil }

    /// Whether a loaded object list has that table or view.
    func isListed(_ key: TableKey) -> Bool {
        databases.matching(key.database).contains { (database: String) -> Bool in
            lists[database]?.objects.relation(named: key.table) != nil
        }
    }

    private func startColumnLoads(_ keys: [TableKey], in currentDatabase: String?) -> [Task<Void, Never>] {
        guard !isStopped else { return [] }
        let moment = now()
        var tasks: [UInt64: Task<Void, Never>] = [:]
        var fresh: [String: [TableKey]] = [:]
        for key in Set(keys) {
            let database = databases.meant(by: key.database, in: currentDatabase)
            let cacheKey = cacheKey(key, in: database)
            if let running = columnLoads[cacheKey] {
                tasks[running.id] = running.task
            } else if columns.needsLoad(cacheKey, now: moment) {
                fresh[database, default: []].append(key)
            }
        }
        for (database, keys) in fresh {
            counter &+= 1
            let id = counter
            let tables = DatabaseTables(database: database, keys: keys, listing: listing(of: database))
            let task = Task { [weak self] in
                guard let self else { return }
                await self.loadColumns(tables, load: id)
            }
            for key in keys { columnLoads[cacheKey(key, in: database)] = RunningLoad(id: id, task: task) }
            tasks[id] = task
        }
        return Array(tasks.values)
    }

    private func loadColumns(_ asked: DatabaseTables, load id: UInt64) async {
        // By number: the names its database is cached under may change meanwhile.
        defer { columnLoads = columnLoads.filter { $0.value.id != id } }
        // The window can close between the load being made and its beginning: a closed connection is not asked.
        guard !isStopped, !Task.isCancelled else { return }
        let epoch = columns.epoch
        let spellings = serverNames(of: asked.keys.map(\.table), in: asked.database)
        do {
            let answer = try await loader.columns(asked.database, spellings)
            await prepareAndPublish(answer, asked, startedAt: epoch)
        } catch {
            guard !isStopped, !error.isCancellation, isCurrent(asked) else { return }
            let slots = asked.keys.map { cacheKey($0, in: asked.database) }
            columns.recordFailure(slots, failure(error).reason, startedAt: epoch, now: now())
        }
    }

    /// The tables of `database` that names in any letter case may mean, as the server spells them.
    private func serverNames(of tables: [String], in database: String) -> [String] {
        let objects = lists[database]?.objects
        return Set(tables.flatMap { objects?.tableNames(matching: $0) ?? [$0] }).sorted()
    }

    /// Prepares loaded columns in their database's index, then publishes them. A list that loads meanwhile brings an index
    /// that has not seen them.
    private func prepareAndPublish(_ answer: [String: [ColumnInfo]], _ asked: DatabaseTables, startedAt epoch: UInt64) async {
        let listed = lists[asked.database]?.objects
        let found = SchemaColumnCache.byKey(answer, database: asked.database) { listed?.relation(named: $0) }
        var prepared: SchemaIndex?
        for _ in 0..<Self.maxPreparations where !isStopped {
            guard let index = lists[asked.database]?.objects.index, index !== prepared else { break }
            await prepare(found, in: index)
            prepared = index
        }
        publish(found, asked, startedAt: epoch)
    }

    private func prepare(_ columns: [TableKey: [ColumnInfo]], in index: SchemaIndex) async {
        let prepare = prepare
        // A background batch's with the background load's priority.
        await Task.detached(priority: Task.currentPriority) { await prepare(columns, index) }.value
    }

    private func publish(_ found: [TableKey: [ColumnInfo]], _ asked: DatabaseTables, startedAt epoch: UInt64) {
        guard !isStopped else { return }
        serverAnswered()
        guard isCurrent(asked) else { return }
        // The cached snapshot is one holder of the dictionary of columns. Others may remain, and the write below then
        // copies the dictionary, not the lists in it (some 0.02 ms for 2,000 tables): an index keeps the one of the last
        // request that named no table, and a request or a preparation in flight its own.
        forgetSnapshots()
        var slots: [TableKey: [ColumnInfo]] = [:]
        for (key, list) in found { slots[cacheKey(key, in: asked.database)] = list }
        let wanted = asked.keys.map { cacheKey($0, in: asked.database) }
        if columns.store(slots, asked: wanted, startedAt: epoch, now: now()) { schemaChanged() }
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
            SchemaCachePolicy.isStale(loadedAt: list.loadedAt, now: moment) && SchemaCachePolicy.mayRetry(listFailures[database], now: moment)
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
        forgetSnapshots()
        if let dropped = change.droppedDatabase.flatMap(databases.listed) { forget(dropped) }
        // Where databases differ only by letter case, which of them was meant is not known for sure.
        let slots = change.tables.flatMap { (key: TableKey) -> [TableKey] in
            let candidates = databases.matching(key.database)
            return candidates.isEmpty ? [key] : candidates.map { cacheKey(key, in: $0) }
        }
        for slot in slots { columnLoads[slot] = nil }
        if columns.invalidate(slots) { schemaChanged() }
        for database in Set(change.databases.compactMap(databases.listed)) {
            backgroundFailures[database] = nil
            relationships.reloadDeclared(database, tables: foreignKeyTables(in: database))
        }
    }

    /// A database that was dropped: it may be created again, with other tables.
    private func forget(_ database: String) {
        counter &+= 1
        if listedSince?[database] != nil { listedSince?[database] = counter }
        lists[database] = nil
        listFailures[database] = nil
        preloadedLists[database] = nil
        let cacheName = databases.cacheName(of: database)
        columns.invalidate(columns.columns.keys.filter { $0.database == cacheName })
        columnLoads = columnLoads.filter { $0.key.database != cacheName }
        relationships.forget(database)
        schemaChanged()
    }

    /// Everything is loaded again when next needed (Refresh Schemas).
    func reset() {
        guard !isStopped else { return }
        forgetSnapshots()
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
        var database: String? = focusRequest.flatMap(databases.listed)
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
        // A minute whatever the reason: nobody waits for it, and any answer ends a lost connection.
        SchemaCachePolicy.mayRetry(failedAt: backgroundFailures[database]?.at, now: now())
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
            if !isStopped, !error.isCancellation { backgroundFailures[database] = failure(error) }
        }
    }

    /// Columns older than `SchemaCachePolicy.maxAge`, database by database. What could not be read again stays cached, and
    /// is not asked for again for a while.
    private func reloadOldColumns(piece: UInt64) async {
        let old = columns.stale(now: now())
        for (cacheName, keys) in Dictionary(grouping: old, by: \.database).sorted(by: { $0.key < $1.key }) {
            let database = databases.database(ofCacheName: cacheName)
            let epoch = columns.epoch
            do {
                try await loadBatches(serverNames(of: keys.map(\.table), in: database), of: database, piece: piece)
                guard background.isCurrent(piece) else { return }
                columns.recordFailure(columns.stale(now: now()).intersection(keys), .refused, startedAt: epoch, now: now())
            } catch {
                guard !isStopped, !error.isCancellation else { return }
                let reason = failure(error).reason
                columns.recordFailure(columns.stale(now: now()).intersection(keys), reason, startedAt: epoch, now: now())
                if !error.isServerRefusal { return }
            }
        }
    }

    private func preloadPlan(of list: LoadedList) async -> ColumnPreloadPlan {
        let (index, text, mode, cache, moment) = (list.objects.index, focusText, focusMode, columns, now())
        let cacheName = databases.cacheName(of: index.database)
        return await Task.detached(priority: .utility) { () -> ColumnPreloadPlan in
            let mentioned = SQLMentionedNames(sql: text, currentDatabase: index.database, mode: mode, maxLength: Self.maxMentionText)
            let limit = ColumnPreloadPlan.tableLimit - cache.count(in: cacheName)
            return ColumnPreloadPlan(index: index, named: mentioned.tables, limit: limit) { (key: TableKey) -> Bool in
                !cache.needsLoad(TableKey(database: cacheName, table: key.table), now: moment)
            }
        }.value
    }

    /// A batch the server refuses (one table it cannot describe) is skipped; two in a row, or nothing but refusals, mean
    /// that it refuses the question.
    private func loadBatches(_ tables: [String], of database: String, piece: UInt64) async throws {
        var refusals = 0
        var refusal: (any Error)?
        var answers = 0
        for batch in ColumnPreloadPlan.batches(of: tables) {
            guard await mayContinue(piece) else { return }
            do {
                try await loadBatch(batch, of: database)
                answers += 1
                refusals = 0
            } catch where error.isServerRefusal {
                refusals += 1
                refusal = error
                if refusals == 2 { throw error }
            }
        }
        if answers == 0, let refusal { throw refusal }
    }

    /// Before each background query: requests' queries go first, and the server gets a moment. `false` once this piece of
    /// work is over.
    private func mayContinue(_ piece: UInt64) async -> Bool {
        if loader.opensTableFiles, background.isCurrent(piece) { await pause(Self.tableFilePause) }
        while background.isCurrent(piece), let (slot, load) = columnLoads.first {
            await load.task.value
            // Ended, whatever became of its entry: waiting for it again would never end.
            if columnLoads[slot]?.id == load.id { columnLoads[slot] = nil }
        }
        return background.isCurrent(piece) && !isStopped
    }

    private func loadBatch(_ tables: [String], of database: String) async throws {
        let keys = Array(Set(tables.map { TableKey(database: database, table: $0) }))
        let asked = DatabaseTables(database: database, keys: keys, listing: listing(of: database))
        let epoch = columns.epoch
        let answer = try await loader.columns(database, serverNames(of: tables, in: database))
        await prepareAndPublish(answer, asked, startedAt: epoch)
    }

    /// The tables to read foreign keys of; `nil` for all. A large database on a server that opens every table's file for
    /// the question is asked only about as many tables as are preloaded.
    private func foreignKeyTables(in database: String) -> [String]? {
        guard loader.opensTableFiles, let objects = lists[database]?.objects, objects.relationCount > ColumnPreloadPlan.tableLimit else { return nil }
        return ColumnPreloadPlan(index: objects.index, named: [], limit: ColumnPreloadPlan.tableLimit) { _ in false }.others
    }
}

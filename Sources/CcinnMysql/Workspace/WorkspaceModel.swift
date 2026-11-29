import CcinnMysqlKit
import Foundation
import Observation
import MySQLKit

struct Toast: Equatable, Identifiable {
    let id = UUID()
    let message: String
    let isError: Bool
}

/// One tab in the workspace.
struct WorkspaceTab: Identifiable, Equatable {
    enum Kind {
        case object(ObjectDetailModel)
        case sql(SQLTabModel)
        case server(ServerModel)
        case knowledge(KnowledgeTabModel)
    }

    let id = UUID()
    let kind: Kind

    static func == (lhs: WorkspaceTab, rhs: WorkspaceTab) -> Bool { lhs.id == rhs.id }

    var isSQL: Bool { if case .sql = kind { true } else { false } }

    @MainActor var title: String {
        switch kind {
        case let .object(model): model.object.name
        case let .sql(model): model.title
        case .server: "Server"
        case .knowledge: "Knowledge"
        }
    }

    @MainActor var subtitle: String? {
        switch kind {
        case let .object(model): model.object.schema
        case let .sql(model): model.database
        case .server: nil
        case let .knowledge(model): model.key.database
        }
    }

    @MainActor var icon: String {
        switch kind {
        case let .object(model): Theme.icon(for: model.object.kind)
        case .sql: "chevron.left.forwardslash.chevron.right"
        case .server: "gauge.with.dots.needle.67percent"
        case .knowledge: "brain"
        }
    }
}

/// Everything a connected window shows: schema tree, open tabs, and caches shared by tabs.
@MainActor
@Observable
final class WorkspaceModel {
    enum DatabaseState {
        case loading
        case loaded(SchemaObjects)
        case failed(String)
    }

    let profile: ConnectionProfile
    let client: MySQLClient
    let history: QueryHistoryStore

    /// What completion knows of this connection's schema, and how often names are used.
    let completionSchema: CompletionSchemaStore
    let completionUsage: CompletionUsageTracker

    var schemas: [SchemaInfo] = [] { didSet { completionSchema.setDatabases(databases) } }
    var databases: [String] { schemas.map(\.name) }
    var showSystemSchemas = false
    var isLoadingDatabases = false
    var databasesError: String?
    var databaseStates: [String: DatabaseState] = [:]
    var expandedDatabases: Set<String> = []
    var sidebarFilter = ""
    var sidebarSelection: String?

    var tabs: [WorkspaceTab] = []
    var selectedTabID: UUID? { didSet { if selectedTabID != oldValue { completionContextDidChange() } } }
    var toast: Toast?

    private var objectLoads: [String: Task<Void, Never>] = [:]
    private var objectLoadGenerations: [String: UInt64] = [:]
    private var objectLoadGeneration: UInt64 = 0
    private var sqlTabCounter = 0
    private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var databaseListLoads: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var databaseListLoad: UInt64 = 0
    /// The window closed: what its tabs still do ends, and nothing new starts.
    @ObservationIgnored private(set) var isShutDown = false

    /// `historyDirectory` and `knowledge`: the app's own, unless a test passes others.
    init(profile: ConnectionProfile, client: MySQLClient, historyDirectory: URL? = nil, knowledge: KnowledgeStore = KnowledgeStore()) {
        self.profile = profile
        self.client = client
        let history = QueryHistoryStore(directory: historyDirectory ?? AppServices.shared.historyDirectory, profileID: profile.id)
        self.history = history
        completionSchema = CompletionSchemaStore(loader: CompletionSchemaLoader(client: client, profile: profile, knowledge: knowledge))
        completionUsage = CompletionUsageTracker(history: { await history.all() })
        completionSchema.loadObjectList = { [weak self] database, reload in await self?.loadObjectList(database, reload: reload) }
    }

    var serverInfo: ServerInfo { client.serverInfo }

    var versionLabel: String { serverInfo.productDescription }

    // MARK: Lifecycle

    func start() {
        reloadDatabaseList()
    }

    /// The window closes. Tabs and their work refer to the workspace: letting go of them here is what releases it, once
    /// the last of their statements and exports has ended.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        for tab in tabs { closeResources(of: tab) }
        tabs.removeAll()
        for load in objectLoads.values { load.cancel() }
        for load in databaseListLoads.values { load.cancel() }
        toastTask?.cancel()
        completionSchema.stop()
        completionUsage.stop()
        let client = client
        Task.detached { await client.close() }
    }

    // MARK: Schema tree

    /// Reloads the list of databases in the background.
    private func reloadDatabaseList() {
        guard !isShutDown else { return }
        databaseListLoad &+= 1
        let load = databaseListLoad
        databaseListLoads[load] = Task {
            await reloadDatabases()
            databaseListLoads[load] = nil
        }
    }

    func reloadDatabases() async {
        guard !isShutDown else { return }
        isLoadingDatabases = true
        defer { isLoadingDatabases = false }
        do {
            let loaded = try await client.schemas()
            guard !isShutDown else { return }
            let names = loaded.map(\.name)
            forgetObjects(except: Set(names))
            schemas = loaded
            databasesError = nil
            if expandedDatabases.isEmpty {
                let preferred = profile.defaultDatabase.flatMap { name in names.first { $0 == name } }
                    ?? loaded.first { !$0.isSystem }?.name
                if let preferred { setExpanded(preferred, true) }
            }
            for database in expandedDatabases where names.contains(database) {
                loadObjects(database: database, force: true)
            }
        } catch {
            databasesError = describe(error)
        }
    }

    /// The lists of databases that are gone, those on their way included.
    private func forgetObjects(except names: Set<String>) {
        for database in Set(databaseStates.keys).union(objectLoads.keys) where !names.contains(database) {
            objectLoadGenerations[database] = nil
            objectLoads[database]?.cancel()
            objectLoads[database] = nil
            databaseStates[database] = nil
        }
    }

    func refreshAll() {
        completionSchema.reset()
        reloadDatabaseList()
    }

    func setExpanded(_ database: String, _ expanded: Bool) {
        if expanded {
            expandedDatabases.insert(database)
            if databaseStates[database] == nil { loadObjects(database: database) }
        } else {
            expandedDatabases.remove(database)
        }
    }

    func loadObjects(database: String, force: Bool = false) {
        guard !isShutDown else { return }
        if !force, let state = databaseStates[database], case .loaded = state { return }
        if objectLoads[database] != nil, !force { return }
        if databaseStates[database] == nil { databaseStates[database] = .loading }
        objectLoadGeneration &+= 1
        let generation = objectLoadGeneration
        objectLoads[database]?.cancel()
        objectLoads[database] = Task {
            // Only the newest load for this database may publish its result or clear the slot.
            defer { if objectLoadGenerations[database] == generation { objectLoads[database] = nil } }
            do {
                let objects = try await client.objects(schema: database)
                let list = await completionSchema.prepareList(of: database, objects: objects.objects)
                guard objectLoadGenerations[database] == generation else { return }
                databaseStates[database] = .loaded(objects)
                completionSchema.objectsDidLoad(list)
            } catch {
                guard objectLoadGenerations[database] == generation, !Task.isCancelled else { return }
                completionSchema.objectsDidFail(database, error)
                // A reload that fails keeps the list already shown.
                if case .loaded? = databaseStates[database] { return }
                databaseStates[database] = .failed(describe(error))
            }
        }
        objectLoadGenerations[database] = generation
    }

    func awaitObjects(database: String) async -> [DatabaseObject]? {
        if case let .loaded(objects)? = databaseStates[database] { return objects.objects }
        loadObjects(database: database)
        while let task = objectLoads[database] {
            await task.value
            if objectLoads[database] == task { break }
        }
        if case let .loaded(objects)? = databaseStates[database] { return objects.objects }
        return nil
    }

    func objects(in database: String) -> [DatabaseObject]? {
        if case let .loaded(objects)? = databaseStates[database] { return objects.objects }
        return nil
    }

    func object(database: String, name: String) -> DatabaseObject? {
        objects(in: database)?.first { $0.name == name }
    }

    // MARK: Completion

    /// Loads a database's object list for completion, unless it has it (`reload`: even then). A running load counts.
    private func loadObjectList(_ database: String, reload: Bool) async {
        if objectLoads[database] == nil, reload || !completionSchema.hasList(of: database) {
            loadObjects(database: database, force: true)
        }
        while let task = objectLoads[database] {
            await task.value
            if objectLoads[database] == task { break }
        }
    }

    /// The SQL tab in front, or its database, changed: that database's schema loads in the background.
    func completionContextDidChange() {
        if let model = selectedSQL {
            completionUsage.prepare()
            completionSchema.focus(on: model.database, text: model.text, mode: model.effectiveLexingMode)
        } else if !tabs.contains(where: \.isSQL) {
            completionSchema.focus(on: nil, text: "")
        }
    }

    /// After DDL: reloads the object lists of the databases `sql` names and what completion knows of its tables.
    /// `mode`: how the session that ran it lexes.
    func schemaDidChange(after sql: String, currentDatabase: String?, mode: SQLLexingMode) {
        guard !isShutDown else { return }
        let change = SchemaChange(sql: sql, currentDatabase: currentDatabase, mode: mode)
        completionSchema.schemaDidChange(change)
        if change.changesDatabaseList { reloadDatabaseList() }
        let named = change.databases.compactMap { (name: String) -> String? in
            databases.contains(name) ? name : databases.first { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        for database in Set(named) where databaseStates[database] != nil {
            loadObjects(database: database, force: true)
        }
    }

    // MARK: Tabs

    var selectedTab: WorkspaceTab? { tabs.first { $0.id == selectedTabID } }

    var selectedSQL: SQLTabModel? {
        if case let .sql(model)? = selectedTab?.kind { return model }
        return nil
    }

    func openObject(_ object: DatabaseObject, section: ObjectDetailModel.Section? = nil) {
        if let existing = tabs.first(where: { if case let .object(model) = $0.kind { model.object.id == object.id } else { false } }) {
            selectedTabID = existing.id
            if let section, case let .object(model) = existing.kind { model.select(section) }
            return
        }
        let model = ObjectDetailModel(object: object, workspace: self)
        if let section { model.select(section) }
        add(WorkspaceTab(kind: .object(model)))
    }

    @discardableResult
    func openSQL(text: String = "", database: String? = nil, run: Bool = false) -> SQLTabModel {
        sqlTabCounter += 1
        let model = SQLTabModel(title: "Query \(sqlTabCounter)", text: text, database: database ?? sidebarContextHint(), workspace: self)
        add(WorkspaceTab(kind: .sql(model)))
        if run { model.runAll() }
        return model
    }

    func openServer(section: ServerModel.Section = .processlist) {
        if let existing = tabs.first(where: { if case .server = $0.kind { true } else { false } }) {
            selectedTabID = existing.id
            if case let .server(model) = existing.kind { model.select(section) }
            return
        }
        let model = ServerModel(workspace: self, section: section)
        add(WorkspaceTab(kind: .server(model)))
    }

    /// The knowledge base of `database` (default: the database in context), one tab per database.
    func openKnowledge(database: String? = nil) {
        guard let database = database ?? currentDatabase else {
            showToast("Choose a database in the sidebar first", isError: true)
            return
        }
        if let existing = tabs.first(where: { if case let .knowledge(model) = $0.kind { model.key.database == database } else { false } }) {
            selectedTabID = existing.id
            return
        }
        guard !KnowledgeExtractor.isSystemDatabase(database) else {
            showToast("“\(database)” is the server's own database; knowledge covers your databases.", isError: true)
            return
        }
        let model = KnowledgeTabModel(workspace: self, database: database)
        add(WorkspaceTab(kind: .knowledge(model)))
    }

    /// Shows a new tab; after the window closed it is closed at once, as nothing would let go of it later.
    private func add(_ tab: WorkspaceTab) {
        guard !isShutDown else { return closeResources(of: tab) }
        tabs.append(tab)
        selectedTabID = tab.id
    }

    /// The database of the selected tab, else the sidebar's.
    var currentDatabase: String? {
        if case let .knowledge(model)? = selectedTab?.kind { return model.key.database }
        return sidebarContextHint()
    }

    func close(_ tab: WorkspaceTab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        closeResources(of: tab)
        tabs.remove(at: index)
        if selectedTabID == tab.id {
            selectedTabID = tabs.indices.contains(index) ? tabs[index].id : tabs.last?.id
        }
        completionContextDidChange()
    }

    func closeSelectedTab() {
        if let selectedTab { close(selectedTab) }
    }

    func selectTab(offset: Int) {
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0.id == selectedTabID } ?? 0
        selectedTabID = tabs[(current + offset + tabs.count) % tabs.count].id
    }

    func moveTab(_ id: UUID, to target: UUID) {
        guard let from = tabs.firstIndex(where: { $0.id == id }), let to = tabs.firstIndex(where: { $0.id == target }), from != to else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: to)
    }

    private func closeResources(of tab: WorkspaceTab) {
        switch tab.kind {
        case let .sql(model): model.close()
        case let .server(model): model.close()
        case let .knowledge(model): model.stopWatching()
        case let .object(model): model.close()
        }
    }

    /// Schema for new SQL tabs: the open object's, the current tab's, or the sidebar's.
    private func sidebarContextHint() -> String? {
        if case let .object(model)? = selectedTab?.kind { return model.object.schema }
        if case let .sql(model)? = selectedTab?.kind { return model.database }
        let configured = profile.defaultDatabase?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Before the database list has loaded, the tab's session uses the profile's default database: completion must too.
        if schemas.isEmpty, let configured, !configured.isEmpty { return configured }
        let preferred = configured.flatMap { name in databases.contains(name) ? name : nil }
        return preferred ?? expandedDatabases.sorted().first
    }

    // MARK: Feedback

    /// Goes nowhere once the window closed.
    func showToast(_ message: String, isError: Bool = false) {
        guard !isShutDown else { return }
        toast = Toast(message: message, isError: isError)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 5 : 2.5))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

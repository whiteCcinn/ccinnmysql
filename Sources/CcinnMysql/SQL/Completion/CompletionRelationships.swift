import CcinnMysqlKit
import Foundation
import MySQLKit

/// How the tables of the loaded databases join: declared foreign keys and the knowledge base's relationships, merged
/// off the main actor whenever either changes.
@MainActor
final class CompletionRelationships {
    private struct Declared {
        var relationships: [SchemaRelationship] = []
        var loadedAt: Date?
        var failure: SchemaLoadFailure?
        /// The newest load; an older one's answer is ignored.
        var generation: UInt64 = 0
    }

    private struct Known {
        var read: KnownRelationships?
        var checkedAt = Date.distantPast
        var isReading = false
    }

    /// The knowledge file is looked at this often at most while completion is in use.
    static let knowledgeCheckInterval: TimeInterval = 5

    /// Under both tables of each relationship.
    private(set) var index: [TableKey: [SchemaRelationship]] = [:]
    /// `index` changed.
    var didChange: @MainActor () -> Void = {}

    private let loader: CompletionSchemaLoader
    private let now: @MainActor () -> Date
    private var declared: [String: Declared] = [:]
    private var known: [String: Known] = [:]
    private var mergeGeneration: UInt64 = 0
    private var isStopped = false

    init(loader: CompletionSchemaLoader, now: @escaping @MainActor () -> Date) {
        self.loader = loader
        self.now = now
    }

    // MARK: Declared foreign keys

    func hasDeclared(_ database: String) -> Bool { declared[database]?.loadedAt != nil }

    /// Never loaded, or loaded too long ago, and not refused within the last minute.
    func needsDeclared(_ database: String) -> Bool {
        guard let state = declared[database] else { return true }
        let moment = now()
        guard SchemaCachePolicy.mayRetry(state.failure, now: moment) else { return false }
        return state.loadedAt.map { SchemaCachePolicy.isStale(loadedAt: $0, now: moment) } ?? true
    }

    /// One query. A server that refuses it is left alone for a minute and what was known stays; any other failure
    /// (the connection broke, a timeout) throws.
    func loadDeclared(_ database: String, tables: [String]?) async throws {
        guard !isStopped else { return }
        let generation = (declared[database]?.generation ?? 0) &+ 1
        declared[database, default: Declared()].generation = generation
        do {
            let keys = try await loader.foreignKeys(database, tables)
            guard !isStopped, declared[database]?.generation == generation else { return }
            let relationships = SchemaRelationships.declared(keys, database: database)
            let changed = declared[database]?.relationships != relationships
            declared[database]?.relationships = relationships
            declared[database]?.loadedAt = now()
            declared[database]?.failure = nil
            if changed { merge() }
        } catch {
            guard !isStopped, declared[database]?.generation == generation else { return }
            declared[database]?.failure = SchemaLoadFailure(error.loadFailureReason, at: now())
            guard error.isServerRefusal else { throw error }
        }
    }

    /// After DDL: the declared keys of `database` are read again now, if they had been.
    func reloadDeclared(_ database: String, tables: [String]?) {
        guard !isStopped, hasDeclared(database) else { return }
        Task { [weak self] in try? await self?.loadDeclared(database, tables: tables) }
    }

    /// The server answers again.
    func forgetConnectionFailures() {
        for database in declared.keys where declared[database]?.failure?.reason == .connection { declared[database]?.failure = nil }
    }

    // MARK: Knowledge base

    /// Reads the database's knowledge when its file changed; looks at most every few seconds.
    func refreshKnown(_ database: String) {
        let state = known[database] ?? Known()
        guard !isStopped, !state.isReading, now().timeIntervalSince(state.checkedAt) >= Self.knowledgeCheckInterval else { return }
        known[database] = Known(read: state.read, checkedAt: now(), isReading: true)
        let loader = loader
        Task(priority: .utility) { [weak self] in
            let read = await loader.knownRelationships(database, state.read)
            self?.didRead(read, of: database)
        }
    }

    private func didRead(_ read: KnownRelationships?, of database: String) {
        // Forgotten meanwhile: the database was dropped, or everything is being refreshed.
        guard !isStopped, known[database] != nil else { return }
        known[database]?.isReading = false
        guard let read else { return }
        let changed = (known[database]?.read?.relationships ?? []) != read.relationships
        known[database]?.read = read
        if changed { merge() }
    }

    // MARK: Forgetting

    /// Everything is read again when next needed; what is known stays until then.
    func expire() {
        for database in declared.keys {
            declared[database]?.loadedAt = nil
            declared[database]?.failure = nil
        }
        for database in known.keys { known[database]?.checkedAt = .distantPast }
    }

    /// Forgets databases not in `databases`.
    func keep(databases: Set<String>) {
        for database in Set(declared.keys).union(known.keys).subtracting(databases) { forget(database) }
    }

    func forget(_ database: String) {
        let hadDeclared = declared.removeValue(forKey: database) != nil
        let hadKnown = known.removeValue(forKey: database) != nil
        if hadDeclared || hadKnown { merge() }
    }

    func stop() {
        isStopped = true
    }

    // MARK: Merging

    private func merge() {
        mergeGeneration &+= 1
        let generation = mergeGeneration
        let sets = declared.values.map(\.relationships) + known.values.compactMap { $0.read?.relationships }
        let current = index
        Task { [weak self] in
            let merged = await Task.detached(priority: .utility) { () -> [TableKey: [SchemaRelationship]]? in
                let merged = SchemaRelationships.index(sets)
                return merged == current ? nil : merged
            }.value
            guard let self, !self.isStopped, generation == self.mergeGeneration, let merged else { return }
            self.index = merged
            self.didChange()
        }
    }
}

extension Error {
    /// The server answered, and said no (a missing privilege, an unknown table on an old version). The connection is fine.
    var isServerRefusal: Bool {
        guard let error = self as? MySQLError else { return false }
        return error.kind == .server || error.kind == .authentication
    }

    /// What a failed load says: nothing about what was asked, when the server could not be reached.
    var loadFailureReason: SchemaLoadFailure.Reason {
        guard let error = self as? MySQLError else { return .refused }
        switch error.kind {
        case .network, .connectionClosed, .dns, .sshTunnel: return .connection
        default: return .refused
        }
    }

    /// The work was abandoned, which says nothing about the server.
    var isCancellation: Bool {
        self is CancellationError || (self as? MySQLError)?.kind == .cancelled
    }
}

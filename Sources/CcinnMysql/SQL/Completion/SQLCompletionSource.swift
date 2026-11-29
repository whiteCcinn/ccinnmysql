import CcinnMysqlKit
import Foundation

/// Answers the completion requests of one SQL tab from the connection's schema.
@MainActor
struct SQLCompletionSource {
    /// Requests up to this many UTF-16 units are answered before `complete` returns, in the key event that made them;
    /// longer ones off the main actor.
    static let synchronousLimit = 20_000

    let schema: CompletionSchemaStore

    /// Delivers what the loaded schema allows, starts loading what it misses, and delivers again if that changed
    /// anything before the returned task was cancelled. Loading goes on when it is: the next request wants it too.
    func complete(_ request: CompletionRequest, in database: String?, options: CompletionOptions,
                  deliver: @escaping @MainActor (CompletionResult) -> Void) -> Task<Void, Never>? {
        let version = schema.version
        let snapshot = schema.snapshot(currentDatabase: database)
        guard request.text.utf16.count > Self.synchronousLimit else {
            let first = CompletionEngine.complete(request, schema: snapshot, options: options)
            let loading = loadMissing(of: first, request, in: database, mode: options.lexingMode)
            deliver(first)
            guard let loading else { return nil }
            return Task { await deliverAgain(request, in: database, options: options, unless: version, after: loading, deliver: deliver) }
        }
        return Task {
            let first = await Self.complete(request, schema: snapshot, options: options)
            // A cancelled request's tables are still about to be needed.
            let loading = loadMissing(of: first, request, in: database, mode: options.lexingMode)
            guard !Task.isCancelled else { return }
            deliver(first)
            guard let loading else { return }
            await deliverAgain(request, in: database, options: options, unless: version, after: loading, deliver: deliver)
        }
    }

    /// An item was accepted: the columns of a table are wanted next.
    func accepted(_ item: CompletionItem, in database: String?, mode: SQLLexingMode = .standard) {
        guard item.kind == .table || item.kind == .view else { return }
        let mentioned = SQLMentionedNames(sql: item.insertText, currentDatabase: database, mode: mode, maxLength: 1_000)
        schema.load(columns: mentioned.tables.filter { schema.isListed($0) }, databases: [], in: database)
    }

    private func loadMissing(of result: CompletionResult, _ request: CompletionRequest, in database: String?, mode: SQLLexingMode)
        -> Task<Void, Never>? {
        schema.requested(in: database, text: request.text, mode: mode)
        guard result.needsMoreSchema else { return nil }
        return schema.load(columns: result.missingColumns, databases: result.missingDatabases, in: database)
    }

    private func deliverAgain(_ request: CompletionRequest, in database: String?, options: CompletionOptions, unless version: UInt64,
                              after loading: Task<Void, Never>, deliver: @MainActor (CompletionResult) -> Void) async {
        await loading.value
        guard !Task.isCancelled, schema.version != version else { return }
        let snapshot = schema.snapshot(currentDatabase: database)
        let again = request.text.utf16.count > Self.synchronousLimit
            ? await Self.complete(request, schema: snapshot, options: options)
            : CompletionEngine.complete(request, schema: snapshot, options: options)
        guard !Task.isCancelled else { return }
        deliver(again)
    }

    /// Runs the (pure) engine off the main actor.
    private nonisolated static func complete(_ request: CompletionRequest, schema: SchemaSnapshot, options: CompletionOptions) async -> CompletionResult {
        await Task.detached(priority: .userInitiated) {
            CompletionEngine.complete(request, schema: schema, options: options)
        }.value
    }
}

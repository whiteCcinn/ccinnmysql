import CcinnMysqlKit
import Foundation

/// How often names were used lately on one connection: from its query history, and from what was accepted in
/// completion. Kept in memory only; the history is counted off the main actor.
@MainActor
final class CompletionUsageTracker {
    /// The history is counted again at most this often.
    static let refreshInterval: TimeInterval = 30

    private let history: @Sendable () async -> [QueryHistoryEntry]
    private let now: @MainActor () -> Date
    private let wait: @Sendable (TimeInterval) async -> Void
    private var fromHistory = CompletionUsage.none
    private var accepted = AcceptedNames()
    /// Both together, until either changes.
    private var combined: CompletionUsage?
    private var countedAt: Date?
    /// Waiting to count; what runs until then is counted with it.
    private var pendingCount: Task<Void, Never>?
    private var isStopped = false

    /// `history`: newest first.
    init(history: @escaping @Sendable () async -> [QueryHistoryEntry], now: @escaping @MainActor () -> Date = { Date() },
         wait: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.history = history
        self.now = now
        self.wait = wait
    }

    var usage: CompletionUsage {
        if let combined { return combined }
        let usage = fromHistory.adding(accepted, now: now())
        combined = usage
        return usage
    }

    /// Counts for the next list already.
    func accepted(_ item: CompletionItem) {
        guard !isStopped else { return }
        accepted.record(item, at: now())
        combined = nil
    }

    /// An editor opened: counts the history if that has not happened yet.
    func prepare() {
        if countedAt == nil { historyDidChange() }
    }

    /// A statement ran: counts the history, now or as soon as the interval allows.
    func historyDidChange() {
        guard !isStopped, pendingCount == nil else { return }
        let elapsed: TimeInterval = countedAt.map { max(0, now().timeIntervalSince($0)) } ?? Self.refreshInterval
        let delay: TimeInterval = max(0, Self.refreshInterval - elapsed)
        let wait = wait
        pendingCount = Task(priority: .utility) { [weak self] in
            if delay > 0 { await wait(delay) }
            await self?.count()
        }
    }

    func stop() {
        isStopped = true
        pendingCount?.cancel()
        pendingCount = nil
    }

    private func count() async {
        guard !isStopped else { return }
        // Statements that run from here on need another count.
        pendingCount = nil
        let moment = now()
        countedAt = moment
        let history = history
        let counted = await Task.detached(priority: .utility) {
            CompletionUsageBuilder.usage(history: await history(), now: moment)
        }.value
        guard !isStopped else { return }
        fromHistory = counted
        combined = nil
    }
}

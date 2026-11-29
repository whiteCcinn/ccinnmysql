import Foundation
import Testing
@testable import CcinnMysqlKit

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func entry(_ sql: String, daysAgo: Double = 0, error: String? = nil) -> QueryHistoryEntry {
    QueryHistoryEntry(sql: sql, database: "shop", executedAt: now.addingTimeInterval(-daysAgo * 86_400), durationMilliseconds: 1, errorMessage: error)
}

@Suite("Completion usage")
struct CompletionUsageTests {
    @Test func namesOfRecentStatementsCount() {
        let usage = CompletionUsageBuilder.usage(history: [entry("SELECT id FROM Orders WHERE `City` = 'London'")], now: now)
        #expect(usage.weight(of: "orders") > 0)
        #expect(usage.weight(of: "CITY") > 0)
        #expect(usage.weight(of: "select") > 0)
        #expect(usage.weight(of: "London") == 0, "what a string says is not a name")
        #expect(usage.weight(of: "customers") == 0)
    }

    @Test func aNameCountsOncePerStatement() {
        let once = CompletionUsageBuilder.usage(history: [entry("SELECT id FROM orders")], now: now)
        let often = CompletionUsageBuilder.usage(history: [entry("SELECT id, id, id, id FROM orders")], now: now)
        #expect(once.weight(of: "id") == often.weight(of: "id"))
    }

    @Test func olderUsesCountLess() {
        let usage = CompletionUsageBuilder.usage(history: [entry("SELECT a"), entry("SELECT b", daysAgo: 14), entry("SELECT c", daysAgo: 400)], now: now)
        #expect(usage.weight(of: "a") > usage.weight(of: "b"))
        #expect(usage.weight(of: "b") > 0)
        #expect(usage.weight(of: "c") == 0)
    }

    @Test func failedStatementsAndFutureDatesDoNoHarm() {
        let usage = CompletionUsageBuilder.usage(history: [entry("SELECT oops", error: "Unknown column"), entry("SELECT later", daysAgo: -3_000)], now: now)
        #expect(usage.weight(of: "oops") == 0)
        #expect(usage.weight(of: "later") == CompletionUsageBuilder.pointsPerUse)
    }

    @Test func onlyTheLatestStatementsAreRead() {
        let history = (0..<CompletionUsageBuilder.maxStatements).map { entry("SELECT c\($0)") } + [entry("SELECT beyond")]
        let usage = CompletionUsageBuilder.usage(history: history, now: now)
        #expect(usage.weight(of: "c0") > 0)
        #expect(usage.weight(of: "beyond") == 0)
    }

    @Test func hugeStatementsAreReadOnlyAtTheirStart() {
        let names = (0..<60_000).map { "n\($0)" }.joined(separator: ",")
        let usage = CompletionUsageBuilder.usage(history: [entry("SELECT " + names)], now: now)
        #expect(usage.weight(of: "n0") > 0)
        #expect(usage.counts.count <= CompletionUsageBuilder.maxNames)
        #expect(usage.weight(of: "n59999") == 0)
    }

    @Test func acceptedNamesCountAndFade() {
        var accepted = AcceptedNames()
        accepted.record("Customers", at: now)
        accepted.record("shop.order_items", at: now)
        let usage = CompletionUsage.none.adding(accepted, now: now)
        #expect(usage.weight(of: "customers") == CompletionUsageBuilder.pointsPerUse)
        #expect(usage.weight(of: "order_items") == CompletionUsageBuilder.pointsPerUse, "a qualified name counts for the name itself")
        let later = CompletionUsage.none.adding(accepted, now: now.addingTimeInterval(400 * 86_400))
        #expect(later.weight(of: "customers") == 0)
    }

    @Test func acceptedNamesAddToTheHistory() {
        var accepted = AcceptedNames()
        accepted.record("orders", at: now)
        let history = CompletionUsageBuilder.usage(history: [entry("SELECT * FROM orders")], now: now)
        #expect(history.adding(accepted, now: now).weight(of: "orders") == 2 * CompletionUsageBuilder.pointsPerUse)
        #expect(history.adding(AcceptedNames(), now: now) == history)
    }

    @Test func acceptedNamesStayBounded() {
        var accepted = AcceptedNames()
        for index in 0..<(AcceptedNames.limit * 3) { accepted.record("n\(index)", at: now.addingTimeInterval(Double(index))) }
        #expect(accepted.count <= AcceptedNames.limit)
        let usage = CompletionUsage.none.adding(accepted, now: now.addingTimeInterval(Double(AcceptedNames.limit * 3)))
        #expect(usage.weight(of: "n\(AcceptedNames.limit * 3 - 1)") > 0, "the latest are kept")
    }

    @Test func snippetsAndEmptyNamesAreNotNames() {
        var accepted = AcceptedNames()
        accepted.record("", at: now)
        accepted.record(CompletionItem(kind: .snippet, label: "customers c ON c.id = o.customer_id", insertText: "", detail: nil), at: now)
        accepted.record(CompletionItem(kind: .value, label: "'paid'", insertText: "'paid'", detail: nil), at: now)
        #expect(accepted.count == 0)
        accepted.record(CompletionItem(kind: .column, label: "city", insertText: "c.city", detail: nil), at: now)
        #expect(accepted.count == 1)
    }
}

@Suite("Completion preferences")
struct CompletionPreferencesTests {
    private func defaults(_ values: [String: Any]) throws -> (UserDefaults, String) {
        let suite = "ccinn-completion-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        for (key, value) in values { defaults.set(value, forKey: key) }
        return (defaults, suite)
    }

    @Test func defaultsWhenNothingIsSet() throws {
        let (store, suite) = try defaults([:])
        defer { store.removePersistentDomain(forName: suite) }
        let preferences = CompletionPreferences(store)
        #expect(preferences == CompletionPreferences())
        #expect(preferences.suggestsWhileTyping)
        #expect(preferences.keywordCase == .followStatement)
        #expect(preferences.qualification == .whenAmbiguous)
        #expect(!preferences.addsTableAliases)
    }

    @Test func storedValuesAndUnreadableOnes() throws {
        let (store, suite) = try defaults(["completionWhileTyping": false, "completionKeywordCase": "lower", "completionQualification": "always",
                                           "completionTableAliases": true])
        defer { store.removePersistentDomain(forName: suite) }
        let preferences = CompletionPreferences(store)
        #expect(!preferences.suggestsWhileTyping)
        #expect(preferences.keywordCase == .lower)
        #expect(preferences.qualification == .always)
        #expect(preferences.addsTableAliases)
        let options = preferences.options(lexingMode: SQLLexingMode(backslashEscapes: false), usage: CompletionUsage(counts: ["a": 1]))
        #expect(options.keywordCase == .lower && options.qualification == .always && options.addsTableAliases)
        #expect(!options.lexingMode.backslashEscapes)
        #expect(options.usage.weight(of: "A") == 1)
        let (broken, brokenSuite) = try defaults(["completionWhileTyping": "maybe", "completionKeywordCase": "Title", "completionQualification": 3])
        defer { broken.removePersistentDomain(forName: brokenSuite) }
        #expect(CompletionPreferences(broken) == CompletionPreferences())
    }

    @Test func backupsCarryThem() {
        var stored: [String: Any] = [:]
        stored["completionWhileTyping"] = false
        stored["completionKeywordCase"] = "followStatement"
        stored["completionQualification"] = "never"
        stored["completionTableAliases"] = true
        let snapshot = BackupSettings.snapshot { (key: String) -> Any? in stored[key] }
        var expected: [String: BackupSettingValue] = [:]
        expected["completionWhileTyping"] = .bool(false)
        expected["completionKeywordCase"] = .string("followStatement")
        expected["completionQualification"] = .string("never")
        expected["completionTableAliases"] = .bool(true)
        #expect(snapshot == expected)
        #expect(Set(BackupSettings.keys) == Set(BackupSettings.rules.keys), "every rule is listed")
        #expect(!BackupSettings.accepts(.string("Title"), forKey: "completionKeywordCase"))
        #expect(!BackupSettings.accepts(.string("true"), forKey: "completionWhileTyping"))
        #expect(!BackupSettings.accepts(.int(1), forKey: "completionTableAliases"))
    }
}

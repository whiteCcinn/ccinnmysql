import CcinnMysqlKit
import Foundation
import MySQLKit
import Testing
@testable import CcinnMysql

private func key(_ table: String, in database: String = "shop") -> TableKey { TableKey(database: database, table: table) }

/// What a source delivered.
@MainActor
private final class Deliveries {
    var results: [CompletionResult] = []
    var labels: [[String]] { results.map { $0.items.map(\.label) } }
}

@Suite("SQL completion source", .serialized)
@MainActor
struct SQLCompletionSourceTests {
    private let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id"), column("total", 2)], "customers": [column("id")]]])

    private func harness() -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server)
        harness.store.setDatabases(["shop", "crm"])
        harness.list(["orders", "customers"], in: "shop")
        harness.publish("shop")
        return harness
    }

    private func ask(_ text: String, _ harness: CompletionSchemaHarness, _ deliveries: Deliveries, options: CompletionOptions = CompletionOptions())
        -> Task<Void, Never>? {
        let request = CompletionRequest(text: text, cursor: text.utf16.count)
        return SQLCompletionSource(schema: harness.store).complete(request, in: { "shop" }, options: options) { deliveries.results.append($0) }
    }

    @Test func aShortRequestIsAnsweredBeforeItReturns() {
        let harness = harness()
        let deliveries = Deliveries()
        let task = ask("SELECT * FROM cus", harness, deliveries)
        #expect(deliveries.labels.first?.first == "customers")
        #expect(deliveries.results.count == 1)
        #expect(deliveries.results.first?.needsMoreSchema == true || task == nil, "nothing missing, nothing to wait for")
    }

    @Test func aLongRequestIsAnsweredLater() async {
        let harness = harness()
        let deliveries = Deliveries()
        let padding = String(repeating: "a", count: SQLCompletionSource.synchronousLimit)
        let task = ask("SELECT '\(padding)' FROM cus", harness, deliveries)
        #expect(deliveries.results.isEmpty)
        await task?.value
        #expect(deliveries.labels.first?.first == "customers")
    }

    @Test func missingColumnsAreLoadedAndDeliveredAgain() async throws {
        let harness = harness()
        let deliveries = Deliveries()
        let task = try #require(ask("SELECT o.tot FROM orders o WHERE o.", harness, deliveries))
        #expect(deliveries.results.count == 1)
        #expect(deliveries.results.first?.items.contains { $0.label == "total" } == false)
        await task.value
        #expect(deliveries.results.count == 2)
        #expect(deliveries.labels.last?.contains("total") == true)
        // Known now: one answer, no task.
        let known = Deliveries()
        #expect(ask("SELECT o.tot FROM orders o WHERE o.", harness, known) == nil)
        #expect(known.results.count == 1)
    }

    @Test func nothingNewIsNotDeliveredAgain() async throws {
        let harness = harness()
        await server.refuseColumns(MySQLError(.server, "denied", code: 1142))
        let deliveries = Deliveries()
        let task = try #require(ask("SELECT * FROM orders o WHERE o.", harness, deliveries))
        await task.value
        #expect(deliveries.results.count == 1)
    }

    @Test func aCancelledRequestIsNotDeliveredAgainButStillLoads() async throws {
        let harness = harness()
        await server.hold()
        let deliveries = Deliveries()
        let task = try #require(ask("SELECT * FROM orders o WHERE o.", harness, deliveries))
        task.cancel()
        #expect(await harness.eventually { await !server.heldQueries.isEmpty })
        await server.release()
        await task.value
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
        #expect(deliveries.results.count == 1)
    }

    /// The tab's database, which a USE changes while a request is in flight.
    private final class Tab { var database: String? = "shop" }

    private func movingHarness() async -> CompletionSchemaHarness {
        await server.set("orders", [column("id"), column("only_in_crm", 2)], in: "crm")
        let harness = harness()
        harness.list(["orders"], in: "crm")
        harness.publish("crm")
        return harness
    }

    @Test func aUseThatEndsMeanwhileIsFollowed() async throws {
        let harness = await movingHarness()
        await server.hold()
        let tab = Tab()
        let deliveries = Deliveries()
        let text = "SELECT * FROM orders o WHERE o."
        let request = CompletionRequest(text: text, cursor: text.utf16.count)
        let task = try #require(SQLCompletionSource(schema: harness.store).complete(request, in: { tab.database }, options: CompletionOptions()) {
            deliveries.results.append($0)
        })
        #expect(await harness.eventually { await !server.heldQueries.isEmpty })
        tab.database = "crm"
        let before = deliveries.results.count
        await server.stopHolding()
        await server.release()
        await task.value
        let later = deliveries.labels.dropFirst(before)
        #expect(later.last?.contains("only_in_crm") == true, "what the new database has")
        #expect(!later.contains { $0.contains("total") }, "nothing of the old one any more")
    }

    @Test func aUseThatEndsWhileALongRequestIsAnswered() async {
        let harness = await movingHarness()
        await harness.store.load(columns: [key("orders")], databases: [], in: "shop").value
        await harness.store.load(columns: [key("orders", in: "crm")], databases: [], in: "crm").value
        let tab = Tab()
        let deliveries = Deliveries()
        let text = "SELECT '" + String(repeating: "a", count: SQLCompletionSource.synchronousLimit) + "' FROM orders o WHERE o."
        let request = CompletionRequest(text: text, cursor: text.utf16.count)
        let task = SQLCompletionSource(schema: harness.store).complete(request, in: { tab.database }, options: CompletionOptions()) {
            deliveries.results.append($0)
        }
        tab.database = "crm"
        await task?.value
        #expect(deliveries.results.count == 1)
        #expect(deliveries.labels.last?.contains("only_in_crm") == true)
    }

    @Test func aDatabaseThatKeepsChangingEndsTheRequest() async {
        let harness = await movingHarness()
        let deliveries = Deliveries()
        var asked = 0
        let text = "SELECT * FROM nowhere n WHERE n."
        let task = SQLCompletionSource(schema: harness.store).complete(CompletionRequest(text: text, cursor: text.utf16.count), in: {
            asked += 1
            return "database \(asked)" // another one each time it is looked at
        }, options: CompletionOptions()) { deliveries.results.append($0) }
        await task?.value
        #expect(asked <= 10)
        #expect(deliveries.results.count == 1, "nothing for a database the tab has left")
    }

    @Test func aCancelledLongRequestDeliversNothing() async {
        let harness = harness()
        let deliveries = Deliveries()
        let padding = String(repeating: "a", count: SQLCompletionSource.synchronousLimit)
        let task = ask("SELECT '\(padding)' FROM cus", harness, deliveries)
        task?.cancel()
        await task?.value
        #expect(deliveries.results.isEmpty)
    }

    @Test func missingListsLoadToo() async throws {
        let harness = harness()
        harness.list(["leads"], in: "crm")
        let deliveries = Deliveries()
        let task = try #require(ask("SELECT * FROM crm.", harness, deliveries))
        await task.value
        #expect(deliveries.labels.last?.contains("leads") == true)
    }

    @Test func aRequestLooksAfterTheListsItNames() async {
        let harness = harness()
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        harness.list(["leads", "added_elsewhere"], in: "crm")
        harness.now += SchemaCachePolicy.maxAge + 100
        let deliveries = Deliveries()
        _ = ask("SELECT * FROM crm.", harness, deliveries)
        #expect(await harness.eventually { harness.store.snapshot(currentDatabase: "shop").object(named: "added_elsewhere", in: "crm") != nil })
    }

    // `FROM orders` was just accepted: its columns are on the way before a column position is reached.
    @Test func anAcceptedTableIsPrefetched() async {
        let harness = harness()
        let source = SQLCompletionSource(schema: harness.store)
        source.accepted(CompletionItem(kind: .table, label: "orders", insertText: "`orders` o", detail: nil), in: "shop")
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
        source.accepted(CompletionItem(kind: .column, label: "customers", insertText: "customers", detail: nil), in: "shop")
        source.accepted(CompletionItem(kind: .table, label: "nowhere", insertText: "nowhere", detail: nil), in: "shop")
        source.accepted(CompletionItem(kind: .table, label: "orders", insertText: "", detail: nil), in: nil)
        await harness.settle()
        #expect(await server.columnQueries.map(\.tables) == [["orders"]])
    }

    @Test func anAcceptedTableIsReadInTheSessionsMode() async {
        let harness = harness()
        let source = SQLCompletionSource(schema: harness.store)
        source.accepted(CompletionItem(kind: .table, label: "orders", insertText: #""orders" o"#, detail: nil), in: "shop", mode: SQLLexingMode(ansiQuotes: true))
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
    }

    @Test func aRequestAfterCreateTableSeesIt() async {
        let harness = harness()
        harness.store.schemaDidChange(SchemaChange(sql: "CREATE TABLE refunds (id INT)", currentDatabase: "shop"))
        harness.list(["orders", "customers", "refunds"], in: "shop")
        harness.publish("shop")
        let deliveries = Deliveries()
        _ = ask("SELECT * FROM ref", harness, deliveries)
        #expect(deliveries.labels.first?.first == "refunds")
    }
}

@Suite("Completion usage tracker", .serialized)
@MainActor
struct CompletionUsageTrackerTests {
    private actor History {
        private(set) var reads = 0
        private var sql: [String]
        init(_ sql: [String]) { self.sql = sql }
        func all(_ date: Date) -> [QueryHistoryEntry] {
            reads += 1
            return sql.map { QueryHistoryEntry(sql: $0, database: "shop", executedAt: date, durationMilliseconds: 1) }
        }
        func add(_ statement: String) { sql.insert(statement, at: 0) }
    }

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func settle() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func theHistoryIsCountedOnceForAnEditor() async {
        let history = History(["SELECT * FROM orders"])
        let clock = Clock()
        let date = clock.now
        let tracker = CompletionUsageTracker(history: { await history.all(date) }, now: { clock.now }, wait: { _ in })
        #expect(tracker.usage == .none)
        tracker.prepare()
        #expect(await eventually { tracker.usage.weight(of: "orders") > 0 })
        tracker.prepare()
        await settle()
        #expect(await history.reads == 1)
    }

    @Test func runsAreCountedAtMostEveryHalfMinute() async {
        let history = History(["SELECT * FROM orders"])
        let clock = Clock()
        let date = clock.now
        let waits = Waits()
        let tracker = CompletionUsageTracker(history: { await history.all(date) }, now: { clock.now }, wait: { await waits.wait($0) })
        tracker.historyDidChange()
        #expect(await eventually { await history.reads == 1 })
        await settle()
        clock.now += 10
        await history.add("SELECT * FROM customers")
        for _ in 0..<10 { tracker.historyDidChange() }
        // At its own (low) priority.
        #expect(await eventually { await !waits.asked.isEmpty })
        await settle()
        #expect(await waits.asked == [20], "one count is waiting, not ten")
        #expect(await history.reads == 1)
        await waits.open()
        #expect(await eventually { tracker.usage.weight(of: "customers") > 0 })
        #expect(await history.reads == 2)
    }

    private actor Waits {
        private(set) var asked: [TimeInterval] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait(_ delay: TimeInterval) async {
            asked.append(delay)
            await withCheckedContinuation { waiting.append($0) }
        }
        func open() {
            for continuation in waiting { continuation.resume() }
            waiting = []
        }
    }

    @Test func acceptedNamesCountAtOnceAndSurviveACount() async {
        let history = History(["SELECT * FROM orders"])
        let clock = Clock()
        let date = clock.now
        let tracker = CompletionUsageTracker(history: { await history.all(date) }, now: { clock.now }, wait: { _ in })
        tracker.accepted(CompletionItem(kind: .table, label: "customers", insertText: "customers", detail: nil))
        let points = tracker.usage.weight(of: "customers")
        #expect(points > 0)
        tracker.prepare()
        #expect(await eventually { tracker.usage.weight(of: "orders") > 0 })
        #expect(tracker.usage.weight(of: "customers") == points)
    }

    @Test func nothingIsCountedAfterStop() async {
        let history = History(["SELECT * FROM orders"])
        let clock = Clock()
        let date = clock.now
        let tracker = CompletionUsageTracker(history: { await history.all(date) }, now: { clock.now }, wait: { _ in })
        tracker.stop()
        tracker.prepare()
        tracker.accepted(CompletionItem(kind: .table, label: "customers", insertText: "customers", detail: nil))
        await settle()
        #expect(await history.reads == 0)
        #expect(tracker.usage == .none)
    }
}

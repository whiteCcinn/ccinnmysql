import CcinnMysqlKit
import Foundation
import MySQLKit
import Testing
@testable import CcinnMysql

private func key(_ table: String, in database: String = "shop") -> TableKey { TableKey(database: database, table: table) }

private let refusal = MySQLError(.server, "SELECT command denied", code: 1142)
private let broken = MySQLError(.network, "The connection broke")

private typealias ColumnQuery = CompletionSchemaServer.ColumnQuery

@Suite("Completion schema: snapshots and requests", .serialized)
@MainActor
struct CompletionSchemaRequestTests {
    private let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id"), column("total", 2)], "customers": [column("id")]],
                                                         "crm": ["leads": [column("id")]]])

    private func harness(namesAreCaseSensitive: Bool = false) -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server, namesAreCaseSensitive: namesAreCaseSensitive)
        harness.store.setDatabases(["shop", "crm", "mysql"])
        harness.list(["orders", "customers"], in: "shop")
        harness.list(["leads"], in: "crm")
        return harness
    }

    @Test func oneIndexPerLoadIsSharedByEverySnapshot() {
        let harness = harness()
        harness.publish("shop")
        let first = harness.store.snapshot(currentDatabase: "shop")
        let second = harness.store.snapshot(currentDatabase: "crm")
        #expect(first.indexes["shop"] === second.indexes["shop"])
        #expect(first.currentDatabase == "shop" && second.currentDatabase == "crm")
        #expect(first.objects(in: "SHOP")?.map(\.name) == ["orders", "customers"])
        #expect(first.objects(in: "crm") == nil, "not loaded")
        let version = harness.store.version
        harness.publish("shop")
        #expect(harness.store.version == version + 1)
        #expect(harness.store.snapshot(currentDatabase: "shop").indexes["shop"] !== first.indexes["shop"], "a reload builds a new one")
        #expect(first.objects(in: "shop")?.count == 2, "a snapshot never changes")
    }

    @Test func commentsReachTheSnapshot() {
        let harness = harness()
        var orders = DatabaseObject(schema: "shop", name: "orders", kind: .table)
        orders.comment = "One row per order"
        harness.objectLists["shop"] = [orders]
        harness.publish("shop")
        #expect(harness.store.snapshot(currentDatabase: "shop").object(named: "ORDERS", in: "shop")?.comment == "One row per order")
    }

    @Test func missingColumnsLoadAndChangeTheVersionOnce() async {
        let harness = harness()
        harness.publish("shop")
        let version = harness.store.version
        await harness.store.load(columns: [key("orders"), key("customers")], databases: []).value
        #expect(harness.columns("shop", "orders") == ["id", "total"])
        #expect(harness.columns("shop", "customers") == ["id"])
        #expect(harness.store.version == version + 1)
        #expect(await server.columnQueries == [ColumnQuery(database: "shop", tables: ["customers", "orders"])], "one query for both")
    }

    @Test func theSameTableIsNotAskedForTwiceAtOnce() async {
        let harness = harness()
        harness.publish("shop")
        await server.hold()
        let first = harness.store.load(columns: [key("orders")], databases: [])
        let second = harness.store.load(columns: [key("orders"), key("customers")], databases: [])
        #expect(await harness.eventually { await server.heldQueries.count == 2 })
        #expect(await server.columnQueries.map(\.tables) == [["orders"], ["customers"]])
        await server.release()
        await first.value
        await second.value
        #expect(harness.columns("shop", "orders") != nil && harness.columns("shop", "customers") != nil)
    }

    // The editor cancels the request of the previous key; what it asked for still arrives.
    @Test func aCancelledRequestStillFillsTheCache() async {
        let harness = harness()
        harness.publish("shop")
        let loading = harness.store.load(columns: [key("orders")], databases: [])
        loading.cancel()
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
    }

    @Test func aMissingTableIsAskedForOnceAMinute() async {
        let harness = harness()
        harness.publish("shop")
        for _ in 0..<5 { await harness.store.load(columns: [key("ord")], databases: []).value }
        #expect(await server.columnQueries.count == 1)
        harness.now += SchemaCachePolicy.failureBackoff + 1
        await harness.store.load(columns: [key("ord")], databases: []).value
        #expect(await server.columnQueries.count == 2)
    }

    // The old cache asked again on every key when the server refused.
    @Test func aRefusingServerIsAskedOnceAMinute() async {
        let harness = harness()
        harness.publish("shop")
        await server.refuseColumns(refusal)
        for _ in 0..<5 { await harness.store.load(columns: [key("orders")], databases: []).value }
        #expect(await server.columnQueries.count == 1)
        await server.refuseColumns(nil)
        harness.now += SchemaCachePolicy.failureBackoff + 1
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(harness.columns("shop", "orders") != nil)
    }

    @Test func missingListsLoadOnceAndFailuresWait() async {
        let harness = harness()
        await harness.store.load(columns: [], databases: ["SHOP", "nowhere"]).value
        #expect(harness.listLoads == ["shop"], "an unknown database is not asked for")
        harness.objectLists["crm"] = nil
        for _ in 0..<3 { await harness.store.load(columns: [], databases: ["crm"]).value }
        #expect(harness.listLoads == ["shop", "crm"])
    }

    // lower_case_table_names=0: keys are lower-cased, the server wants its own spelling.
    @Test func caseSensitiveServersAreAskedWithTheirOwnSpelling() async {
        await server.set("Invoices", [column("id"), column("due", 2)], in: "shop")
        let harness = harness(namesAreCaseSensitive: true)
        harness.list(["Invoices"], in: "shop")
        await harness.store.load(columns: [key("invoices")], databases: []).value
        #expect(harness.listLoads == ["shop"], "only the list knows the spelling")
        #expect(await server.columnQueries == [ColumnQuery(database: "shop", tables: ["Invoices"])])
        #expect(harness.columns("shop", "INVOICES") == ["id", "due"])
    }

    /// Databases `Shop` and `shop`, each with a table `orders` of its own.
    private func twoShops() async -> CompletionSchemaHarness {
        await server.set("orders", [column("id"), column("only_in_shop", 2)], in: "shop")
        await server.set("orders", [column("id"), column("only_in_Shop", 2)], in: "Shop")
        await server.set("big", [column("id")], in: "Shop")
        let harness = harness(namesAreCaseSensitive: true)
        harness.store.setDatabases(["Shop", "shop", "crm"])
        harness.list(["orders"], in: "shop")
        harness.list(["orders", "big"], in: "Shop")
        harness.publish("shop")
        harness.publish("Shop")
        return harness
    }

    @Test func databasesThatDifferOnlyByCaseKeepTheirOwnTables() async {
        let harness = await twoShops()
        for (database, only) in [("Shop", "only_in_Shop"), ("shop", "only_in_shop")] {
            await harness.store.load(columns: [key("orders")], databases: [], in: database).value
            #expect(harness.columns(database, "orders") == ["id", only])
        }
        // Both stay known, whichever loaded last.
        #expect(harness.columns("Shop", "orders") == ["id", "only_in_Shop"])
        #expect(harness.columns("shop", "orders") == ["id", "only_in_shop"])
        #expect(await server.columnQueries.map(\.database) == ["Shop", "shop"], "each asked about its own only")
        #expect(harness.store.snapshot(currentDatabase: "Shop").objects(in: "shop")?.map(\.name) == ["orders", "big"])
        #expect(harness.store.snapshot(currentDatabase: "shop").objects(in: "shop")?.map(\.name) == ["orders"])
    }

    @Test func eachOfThemPreloadsDropsAndGetsOldOnItsOwn() async {
        let harness = await twoShops()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { harness.columns("shop", "orders") == ["id", "only_in_shop"] })
        #expect(harness.columns("Shop", "orders") == nil)
        harness.store.focus(on: "Shop", text: "")
        #expect(await harness.eventually { harness.columns("Shop", "big") != nil })
        #expect(harness.columns("Shop", "orders") == ["id", "only_in_Shop"])
        // A table only one of them has lost.
        harness.list([], in: "shop")
        harness.publish("shop")
        #expect(harness.columns("shop", "orders") == nil)
        #expect(harness.columns("Shop", "orders") != nil)
        // Old ones are read again from where they came.
        await server.set("orders", [column("id"), column("new", 2)], in: "Shop")
        harness.now += SchemaCachePolicy.maxAge + 100
        harness.store.requested(in: "Shop")
        #expect(await harness.eventually { harness.columns("Shop", "orders") == ["id", "new"] })
    }

    @Test func ddlForgetsTheTableInBothAndADropOnlyTheDroppedOne() async {
        let harness = await twoShops()
        for database in ["Shop", "shop"] { await harness.store.load(columns: [key("orders")], databases: [], in: database).value }
        harness.store.schemaDidChange(SchemaChange(sql: "DROP DATABASE shop", currentDatabase: "crm"))
        #expect(harness.columns("Shop", "orders") != nil)
        harness.publish("shop")
        #expect(harness.columns("shop", "orders") == nil)
        await harness.store.load(columns: [key("orders")], databases: [], in: "shop").value
        // Which of the two a DDL statement meant is not known for sure.
        harness.store.schemaDidChange(SchemaChange(sql: "ALTER TABLE orders ADD c INT", currentDatabase: "shop"))
        #expect(harness.columns("Shop", "orders") == nil && harness.columns("shop", "orders") == nil)
    }

    @Test func aSecondSpellingThatAppearsTakesNothingOver() async {
        await server.set("orders", [column("id"), column("only_in_shop", 2)], in: "shop")
        let harness = harness(namesAreCaseSensitive: true)
        harness.store.setDatabases(["shop"])
        harness.list(["orders"], in: "shop")
        harness.publish("shop")
        await harness.store.load(columns: [key("orders")], databases: [], in: "shop").value
        harness.store.setDatabases(["Shop", "shop"])
        #expect(harness.columns("Shop", "orders") == nil, "not the other's")
        harness.store.setDatabases(["shop"])
        await harness.store.load(columns: [key("orders")], databases: [], in: "shop").value
        #expect(harness.columns("shop", "orders") == ["id", "only_in_shop"])
    }

    // The database's cache name changes while its columns are being read: nothing is left behind that would keep the
    // background load waiting for ever.
    @Test func aSecondSpellingThatAppearsDuringALoad() async {
        await server.set("orders", [column("id"), column("only_in_shop", 2)], in: "shop")
        let harness = harness(namesAreCaseSensitive: true)
        harness.store.setDatabases(["shop"])
        harness.list(["orders"], in: "shop")
        harness.publish("shop")
        await server.hold()
        let loading = harness.store.load(columns: [key("orders")], databases: [], in: "shop")
        harness.store.setDatabases(["Shop", "shop"])
        #expect(await harness.eventually { await !server.heldQueries.isEmpty })
        harness.store.setDatabases(["Shop", "shop", "crm"])
        await server.stopHolding()
        await server.release()
        await loading.value
        #expect(harness.columns("shop", "orders") == ["id", "only_in_shop"], "its own, under its new cache name")
        #expect(harness.columns("Shop", "orders") == nil)
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        harness.store.focus(on: "crm", text: "")
        #expect(await harness.eventually { harness.columns("crm", "leads") != nil })
    }

    @Test func tablesThatDifferOnlyByCaseAreBothAskedFor() async {
        await server.set("Orders", [column("id"), column("legacy", 2)], in: "shop")
        let harness = harness(namesAreCaseSensitive: true)
        harness.list(["orders", "Orders"], in: "shop")
        harness.publish("shop")
        await harness.store.load(columns: [key("orders")], databases: [], in: "shop").value
        #expect(await server.columnQueries.map(\.tables) == [["Orders", "orders"]])
        #expect(harness.columns("shop", "ORDERS") == ["id", "total", "legacy"], "a column that exists in either is not missing")
    }

    @Test func droppedDatabasesLeaveTheSnapshot() async {
        let harness = harness()
        harness.publish("shop")
        harness.publish("crm")
        await harness.store.load(columns: [key("leads", in: "crm")], databases: []).value
        harness.store.setDatabases(["shop"])
        let snapshot = harness.store.snapshot(currentDatabase: "shop")
        #expect(snapshot.objects(in: "crm") == nil)
        #expect(snapshot.columns(database: "crm", table: "leads") == nil)
        #expect(snapshot.objects(in: "shop") != nil)
    }

    @Test func twoWindowsOnOneConnectionAreIndependent() async {
        let first = harness()
        let second = harness()
        first.publish("shop")
        second.publish("shop")
        await first.store.load(columns: [key("orders")], databases: []).value
        first.store.stop()
        await second.store.load(columns: [key("orders")], databases: []).value
        #expect(second.columns("shop", "orders") != nil)
    }

    // The window closes while requests wait, on a query of their own and on a list still loading: they end, whether the
    // server gives up its query or answers it, and closing twice is closing once.
    @Test(arguments: [false, true])
    func requestsThatWaitEndWhenTheWindowCloses(theServerAnswersAnyway: Bool) async {
        let harness = harness(namesAreCaseSensitive: true)
        if theServerAnswersAnyway { await server.answerCancelledQueries() }
        harness.publish("shop")
        await server.hold()
        let running = harness.store.load(columns: [key("orders")], databases: [])
        let joined = harness.store.load(columns: [key("orders"), key("customers")], databases: [])
        let behindAList = harness.store.load(columns: [key("leads", in: "crm")], databases: ["crm"])
        #expect(await harness.eventually { await server.heldQueries.count >= 2 })
        harness.store.stop()
        harness.store.stop()
        await server.stopHolding() // a query already on its way arrives after the release
        await server.release()
        for task in [running, joined, behindAList] { await task.value }
        #expect(await server.cancelledQueries >= 2, "the server does not go on working for nobody")
        await harness.store.load(columns: [key("orders")], databases: ["mysql"]).value
        #expect(!harness.listLoads.contains("mysql"), "nothing is asked of a closed connection")
        #expect(harness.columns("shop", "orders") == nil)
        #expect(await server.expiredGates == 0)
    }

    // The load's task exists but has not begun when the window closes.
    @Test func aLoadThatHasNotBegunAsksNothingOfAClosedConnection() async {
        let harness = harness()
        harness.publish("shop")
        let load = harness.store.load(columns: [key("orders")], databases: [])
        harness.store.stop()
        await load.value
        #expect(await server.columnQueries.isEmpty)
    }

    @Test func aLoadThatHasNotBegunIsNotLeftWaiting() async {
        let harness = harness()
        harness.publish("shop")
        await server.hold()
        let load = harness.store.load(columns: [key("orders")], databases: [])
        harness.store.stop()
        await server.release()
        await load.value
        #expect(await server.expiredGates == 0)
        #expect(await server.columnQueries.isEmpty)
    }

    // Closing the window, then connecting again: the old window's late answers go nowhere.
    @Test(arguments: [false, true])
    func nothingArrivesAfterStop(theServerAnswersAnyway: Bool) async {
        let harness = harness()
        harness.publish("shop")
        if theServerAnswersAnyway { await server.answerCancelledQueries() }
        await server.hold()
        let loading = harness.store.load(columns: [key("orders")], databases: [])
        #expect(await harness.eventually { await !server.heldQueries.isEmpty })
        let version = harness.store.version
        harness.store.stop()
        await server.release()
        await loading.value
        harness.publish("shop")
        harness.store.focus(on: "shop", text: "")
        harness.store.setDatabases([])
        await harness.settle()
        #expect(harness.store.version == version)
        #expect(harness.columns("shop", "orders") == nil)
        #expect(await server.columnQueries.count == 1)
    }
}

@Suite("Completion schema: DDL and age", .serialized)
@MainActor
struct CompletionSchemaChangeTests {
    private let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id")], "customers": [column("id")]]])

    private func harness() -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server)
        harness.store.setDatabases(["shop", "crm"])
        harness.list(["orders", "customers"], in: "shop")
        harness.publish("shop")
        return harness
    }

    private func change(_ sql: String) -> SchemaChange { SchemaChange(sql: sql, currentDatabase: "shop") }

    @Test func alterDropsTheColumnsAndOnlyThose() async {
        let harness = harness()
        await harness.store.load(columns: [key("orders"), key("customers")], databases: []).value
        await server.set("orders", [column("id"), column("paid_at", 2)], in: "shop")
        harness.store.schemaDidChange(change("ALTER TABLE orders ADD COLUMN paid_at DATETIME"))
        #expect(harness.columns("shop", "orders") == nil)
        #expect(harness.columns("shop", "customers") == ["id"])
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(harness.columns("shop", "orders") == ["id", "paid_at"])
    }

    @Test func columnsReadBeforeTheAlterAreNotBelieved() async {
        let harness = harness()
        await server.hold()
        let before = harness.store.load(columns: [key("orders")], databases: [])
        #expect(await harness.eventually { await !server.heldQueries.isEmpty })
        await server.set("orders", [column("id"), column("paid_at", 2)], in: "shop")
        harness.store.schemaDidChange(change("ALTER TABLE orders ADD COLUMN paid_at DATETIME"))
        await server.stopHolding()
        // A request right after the DDL does not wait for the old answer.
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(harness.columns("shop", "orders") == ["id", "paid_at"])
        #expect(await server.heldQueries.count == 1, "the older query is still out")
        await server.release()
        await before.value
        #expect(harness.columns("shop", "orders") == ["id", "paid_at"], "the older answer arrived last and is ignored")
    }

    @Test func aCreatedTableIsSuggestedRightAfterTheReload() async {
        let harness = harness()
        await harness.store.load(columns: [key("refunds")], databases: []).value // asked for before it existed
        await server.set("refunds", [column("id")], in: "shop")
        harness.store.schemaDidChange(change("CREATE TABLE refunds (id INT)"))
        harness.list(["orders", "customers", "refunds"], in: "shop")
        harness.publish("shop")
        #expect(harness.store.snapshot(currentDatabase: "shop").object(named: "refunds", in: "shop") != nil)
        await harness.store.load(columns: [key("refunds")], databases: []).value
        #expect(harness.columns("shop", "refunds") == ["id"], "having been missing does not delay it")
    }

    // Dropped by another client, or with its database (DROP DATABASE, then CREATE DATABASE): only the new list says so.
    @Test func columnsOfTablesNoLongerListedAreForgotten() async {
        let harness = harness()
        await harness.store.load(columns: [key("orders"), key("customers")], databases: []).value
        harness.list(["orders"], in: "shop")
        let version = harness.store.version
        harness.publish("shop")
        #expect(harness.columns("shop", "customers") == nil)
        #expect(harness.columns("shop", "orders") == ["id"])
        #expect(harness.store.version == version + 1)
    }

    // A procedure, trigger or event may be called as the dropped table was.
    @Test func anotherKindOfObjectIsNotTheTable() async {
        for kind in [ObjectKind.procedure, .function, .trigger, .event] {
            let harness = harness()
            await harness.store.load(columns: [key("orders"), key("customers")], databases: []).value
            harness.list(["orders"], in: "shop")
            harness.add(kind, "customers", in: "shop")
            harness.publish("shop")
            #expect(harness.columns("shop", "customers") == nil, "\(kind)")
            #expect(harness.columns("shop", "orders") != nil)
            #expect(!harness.store.isListed(key("customers")) && harness.store.isListed(key("orders")))
        }
    }

    // `Orders` is the table; the procedure `ORDERS` must not lend it its spelling.
    @Test func aTableIsAskedForByItsOwnSpelling() async {
        await server.set("Invoices", [column("id")], in: "shop")
        let harness = CompletionSchemaHarness(server, namesAreCaseSensitive: true)
        harness.store.setDatabases(["shop"])
        harness.add(.procedure, "INVOICES", in: "shop")
        harness.add(.table, "Invoices", in: "shop")
        harness.publish("shop")
        await harness.store.load(columns: [key("invoices")], databases: []).value
        #expect(harness.columns("shop", "invoices") == ["id"])
    }

    /// Loads the columns of `crm.leads` while `meanwhile` happens, and says what is cached of them afterwards.
    private func loading(_ harness: CompletionSchemaHarness, _ meanwhile: () -> Void) async -> [String]? {
        await server.hold()
        let loading = harness.store.load(columns: [key("leads", in: "crm")], databases: [], in: "shop")
        #expect(await harness.eventually { await !server.heldQueries.isEmpty })
        meanwhile()
        await server.stopHolding()
        await server.release()
        await loading.value
        return harness.columns("crm", "leads")
    }

    @Test func columnsOfADatabaseThatWentMeanwhileAreNotKept() async {
        await server.set("leads", [column("id")], in: "crm")
        let harness = harness()
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        #expect(await loading(harness) { harness.store.setDatabases(["shop"]) } == nil)
        // Nor is the table remembered as missing once its database is there again.
        harness.store.setDatabases(["shop", "crm"])
        await harness.store.load(columns: [key("leads", in: "crm")], databases: [], in: "shop").value
        #expect(harness.columns("crm", "leads") == ["id"])
    }

    @Test func columnsOfADatabaseThatWentAndCameMeanwhileAreNotKept() async {
        await server.set("leads", [column("id")], in: "crm")
        let harness = harness()
        #expect(await loading(harness) {
            harness.store.setDatabases(["shop"])
            harness.store.setDatabases(["shop", "crm"])
        } == nil, "another database of that name")
        await server.refuseColumns(refusal)
        #expect(await loading(harness) {
            harness.store.setDatabases(["shop"])
            harness.store.setDatabases(["shop", "crm"])
        } == nil)
        await server.refuseColumns(nil)
        await harness.store.load(columns: [key("leads", in: "crm")], databases: [], in: "shop").value
        #expect(harness.columns("crm", "leads") == ["id"], "a failure from before does not count either")
    }

    // Dropped and created again at once: the list of databases never shows it gone.
    @Test func columnsAskedBeforeADropAreNotKept() async {
        await server.set("leads", [column("id")], in: "crm")
        for sql in ["DROP DATABASE crm", "CREATE OR REPLACE DATABASE crm"] {
            let harness = harness()
            #expect(await loading(harness) {
                harness.store.schemaDidChange(change(sql))
                harness.store.schemaDidChange(change("CREATE DATABASE crm"))
                harness.store.setDatabases(["shop", "crm"])
            } == nil, "\(sql)")
            await harness.store.load(columns: [key("leads", in: "crm")], databases: [], in: "shop").value
            #expect(harness.columns("crm", "leads") == ["id"])
        }
    }

    @Test func columnsAreKeptWhenTheirDatabaseStays() async {
        await server.set("leads", [column("id")], in: "crm")
        let listed = harness()
        #expect(await loading(listed) { listed.store.setDatabases(["crm", "shop", "new"]) } == ["id"])
        let unknown = CompletionSchemaHarness(server)
        #expect(await loading(unknown) { unknown.store.setDatabases(["crm", "shop"]) } == ["id"], "asked for before the list was known")
        let unlisted = CompletionSchemaHarness(server)
        unlisted.store.setDatabases(["shop"])
        #expect(await loading(unlisted) { unlisted.store.setDatabases(["shop"]) } == ["id"], "created elsewhere since: asked for all the same")
    }

    // The Mac's clock can be set back; ages and waits do not depend on it.
    @Test func theClockOfAgesNeverGoesBack() {
        var last = CompletionClock.now()
        for _ in 0..<1_000 {
            let next = CompletionClock.now()
            #expect(next >= last)
            last = next
        }
        let start = CompletionClock.now(elapsed: .zero)
        #expect(abs(CompletionClock.now(elapsed: .seconds(400)).timeIntervalSince(start) - 400) < 0.001)
        #expect(CompletionClock.now(elapsed: .seconds(-5)) == start, "an age is never negative")
    }

    @Test func aListOfADatabaseNoLongerListedIsNotKept() async {
        let harness = harness()
        harness.store.setDatabases(["shop"])
        harness.list([], in: "crm")
        harness.publish("crm") // it was on its way
        #expect(harness.store.snapshot(currentDatabase: "shop").objects(in: "crm") == nil)
        harness.store.setDatabases(["shop", "crm"])
        harness.list(["leads"], in: "crm")
        await harness.store.load(columns: [], databases: ["crm"]).value
        #expect(harness.store.snapshot(currentDatabase: "shop").objects(in: "crm")?.map(\.name) == ["leads"])
    }

    @Test func listsThatArriveBeforeTheDatabasesAreKnownAreKept() async {
        let harness = CompletionSchemaHarness(server)
        harness.list(["orders"], in: "shop")
        harness.publish("shop")
        #expect(harness.store.snapshot(currentDatabase: "shop").objects(in: "shop") != nil)
        harness.store.setDatabases(["shop"])
        #expect(harness.store.snapshot(currentDatabase: "shop").objects(in: "shop") != nil)
    }

    @Test func foreignKeysAreReadAgainAfterDDL() async {
        let harness = harness()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.foreignKeyQueries.count == 1 })
        await harness.settle()
        await server.setKeys(["orders": [ForeignKeyInfo(name: "fk", columns: ["customer_id"], referencedSchema: "shop", referencedTable: "customers",
                                                        referencedColumns: ["id"])]], in: "shop")
        harness.store.schemaDidChange(change("ALTER TABLE orders ADD CONSTRAINT fk FOREIGN KEY (customer_id) REFERENCES customers (id)"))
        #expect(await harness.eventually { harness.store.snapshot(currentDatabase: "shop").relationshipsByTable[key("customers")]?.count == 1 })
        await server.setKeys([:], in: "shop")
        harness.store.schemaDidChange(change("ALTER TABLE orders DROP FOREIGN KEY fk"))
        #expect(await harness.eventually { harness.store.snapshot(currentDatabase: "shop").relationshipsByTable.isEmpty })
    }

    @Test func listsOfOtherDatabasesInUseReloadToo() async {
        for text in ["SELECT * FROM crm.", "SELECT * FROM crm.leads l WHERE l.", "SELECT * FROM `CRM`.le"] {
            let harness = harness()
            harness.list(["leads"], in: "crm")
            harness.publish("crm")
            harness.store.requested(in: "shop", text: text)
            await harness.settle()
            #expect(harness.listLoads.isEmpty, "nothing is old yet")
            harness.list(["leads", "added_elsewhere"], in: "crm")
            harness.now += SchemaCachePolicy.maxAge + 100
            harness.store.requested(in: "shop", text: text)
            #expect(await harness.eventually { harness.store.snapshot(currentDatabase: "shop").object(named: "added_elsewhere", in: "crm") != nil }, "\(text)")
        }
    }

    @Test func listsOfDatabasesNotInUseDoNotReload() async {
        let harness = harness()
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        harness.now += SchemaCachePolicy.maxAge + 100
        harness.store.requested(in: "shop", text: "SELECT crm FROM orders")
        #expect(await harness.eventually { harness.listLoads == ["shop"] })
        await harness.settle()
        #expect(harness.listLoads == ["shop"])
    }

    @Test func aDroppedDatabaseIsForgottenAtOnce() async {
        await server.set("leads", [column("id")], in: "crm")
        let harness = harness()
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        await harness.store.load(columns: [key("leads", in: "crm"), key("orders")], databases: []).value
        harness.store.schemaDidChange(change("DROP DATABASE crm"))
        let snapshot = harness.store.snapshot(currentDatabase: "shop")
        #expect(snapshot.objects(in: "crm") == nil)
        #expect(snapshot.columns(database: "crm", table: "leads") == nil)
        #expect(snapshot.columns(database: "shop", table: "orders") != nil)
        // Created again by the next statement: its list is what the server says now.
        harness.store.schemaDidChange(change("CREATE DATABASE crm"))
        harness.list([], in: "crm")
        harness.publish("crm")
        #expect(harness.store.snapshot(currentDatabase: "shop").objects(in: "crm")?.isEmpty == true)
    }

    @Test func refreshLoadsEverythingAgain() async {
        let harness = harness()
        await harness.store.load(columns: [key("orders"), key("gone")], databases: []).value
        harness.store.reset()
        #expect(harness.columns("shop", "orders") == nil)
        await harness.store.load(columns: [key("orders"), key("gone")], databases: []).value
        #expect(harness.columns("shop", "orders") != nil)
        #expect(await server.columnQueries.count == 2, "what was missing is asked for again too")
    }

    @Test func oldListsAndColumnsReloadInTheBackground() async {
        let harness = harness()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
        await harness.settle()
        await server.set("orders", [column("id"), column("paid_at", 2)], in: "shop")
        harness.store.requested(in: "shop")
        await harness.settle()
        #expect(harness.listLoads.isEmpty, "nothing is old yet")
        harness.now += SchemaCachePolicy.maxAge + 60
        harness.store.requested(in: "shop")
        #expect(await harness.eventually { harness.columns("shop", "orders") == ["id", "paid_at"] })
        #expect(harness.listLoads == ["shop"])
        let queries = await server.columnQueries.count
        for _ in 0..<5 { harness.store.requested(in: "shop") }
        await harness.settle()
        #expect(await server.columnQueries.count == queries, "every key does not check again")
    }
}

/// A connection that broke, and came back.
@Suite("Completion schema: lost connections", .serialized)
@MainActor
struct CompletionConnectionFailureTests {
    private let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id")], "customers": [column("id")]], "crm": ["leads": [column("id")]]])

    private func harness() -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server)
        harness.store.setDatabases(["shop", "crm"])
        harness.list(["orders", "customers"], in: "shop")
        harness.publish("shop")
        return harness
    }

    @Test func aTableIsAskedForAgainAfterSecondsNotAMinute() async {
        let harness = harness()
        await server.refuseColumns(broken)
        for _ in 0..<10 { await harness.store.load(columns: [key("orders")], databases: []).value }
        #expect(await server.columnQueries.count == 1, "not on every key")
        await server.refuseColumns(nil)
        harness.now += SchemaCachePolicy.connectionBackoff + 1
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(harness.columns("shop", "orders") == ["id"])
    }

    @Test func whatTheServerRefusesStillWaitsAMinute() async {
        let harness = harness()
        await server.refuseColumns(refusal)
        await harness.store.load(columns: [key("orders")], databases: []).value
        harness.now += SchemaCachePolicy.connectionBackoff + 1
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(await server.columnQueries.count == 1)
    }

    @Test func oneAnswerBringsEverythingBack() async {
        let harness = harness()
        await server.refuseColumns(broken)
        await harness.store.load(columns: [key("orders")], databases: []).value
        await server.refuseColumns(nil)
        await harness.store.load(columns: [key("customers")], databases: []).value
        #expect(harness.columns("shop", "customers") != nil)
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(harness.columns("shop", "orders") != nil, "at once: the connection works")
    }

    @Test func aListThatArrivesBringsThemBackToo() async {
        let harness = harness()
        await server.refuseColumns(broken)
        await harness.store.load(columns: [key("orders")], databases: []).value
        await server.refuseColumns(nil)
        harness.publish("shop")
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(harness.columns("shop", "orders") != nil)
    }

    @Test func listsWaitLikeColumns() async {
        let harness = harness()
        harness.listError = broken
        for _ in 0..<5 { await harness.store.load(columns: [], databases: ["crm"]).value }
        #expect(harness.listLoads == ["crm"])
        harness.list(["leads"], in: "crm")
        harness.now += SchemaCachePolicy.connectionBackoff + 1
        await harness.store.load(columns: [], databases: ["crm"]).value
        #expect(harness.store.snapshot(currentDatabase: "crm").objects(in: "crm")?.count == 1)
    }

    @Test func theBackgroundLoadGoesOnOnceARequestGotThrough() async {
        let harness = harness()
        await server.refuseColumns(broken)
        harness.store.focus(on: "shop", text: "SELECT * FROM customers")
        #expect(await harness.eventually { await server.columnQueries.count == 1 })
        for _ in 0..<5 { harness.store.requested(in: "shop") }
        await harness.settle()
        #expect(await server.columnQueries.count == 1, "it does not knock on every key")
        await server.refuseColumns(nil)
        await server.set("leads", [column("id")], in: "crm")
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        harness.store.requested(in: "shop")
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil && harness.columns("shop", "customers") != nil })
    }
}

/// Columns that got old reload whatever database the tab is in.
@Suite("Completion schema: old columns", .serialized)
@MainActor
struct CompletionOldColumnsTests {
    private let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id")]], "crm": ["leads": [column("id")]]])

    private func harness() async -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server)
        harness.store.setDatabases(["shop", "crm", "mysql"])
        harness.list(["orders"], in: "shop")
        harness.publish("shop")
        await harness.store.load(columns: [key("orders")], databases: []).value
        await server.set("orders", [column("id"), column("paid_at", 2)], in: "shop")
        return harness
    }

    private func reloads(_ harness: CompletionSchemaHarness, in database: String?) async -> Bool {
        harness.store.requested(in: database)
        await harness.settle()
        let early = harness.columns("shop", "orders")
        #expect(early == ["id"], "not before it is old")
        harness.now += SchemaCachePolicy.maxAge + 100
        harness.store.requested(in: database)
        return await harness.eventually { harness.columns("shop", "orders") == ["id", "paid_at"] }
    }

    @Test func inATabWithoutADatabase() async {
        let harness = await harness()
        harness.store.focus(on: nil, text: "")
        #expect(await reloads(harness, in: nil))
    }

    @Test func inATabInASystemDatabase() async {
        let harness = await harness()
        harness.store.focus(on: "mysql", text: "")
        #expect(await reloads(harness, in: "mysql"))
    }

    @Test func inATabWhoseOwnListCannotBeLoaded() async {
        let harness = await harness()
        harness.store.focus(on: "crm", text: "") // no list: it fails
        #expect(await harness.eventually { harness.listLoads.contains("crm") })
        #expect(await reloads(harness, in: "crm"))
    }

    @Test func whileTheFocusedDatabasesLoadIsBackingOff() async {
        let harness = await harness()
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        await server.refuseColumns(broken)
        harness.store.focus(on: "crm", text: "")
        await harness.settle()
        await server.refuseColumns(nil)
        harness.now += SchemaCachePolicy.maxAge + 100
        // A minute has passed too: both go on.
        harness.store.requested(in: "crm")
        #expect(await harness.eventually { harness.columns("shop", "orders") == ["id", "paid_at"] })
        #expect(await harness.eventually { harness.columns("crm", "leads") != nil })
    }

    @Test func aFailingReloadIsNotRepeatedOnEveryKey() async {
        let harness = await harness()
        harness.store.focus(on: nil, text: "")
        await server.refuseColumns(refusal)
        let before = await server.columnQueries.count
        harness.now += SchemaCachePolicy.maxAge + 100
        for _ in 0..<10 { harness.store.requested(in: nil) }
        await harness.settle()
        harness.now += 31 // the next look at what is old
        for _ in 0..<10 { harness.store.requested(in: nil) }
        await harness.settle()
        #expect(await server.columnQueries.count == before + 1, "once, and then not for a minute")
        #expect(harness.columns("shop", "orders") == ["id"], "what is known stays")
        await server.refuseColumns(nil)
        harness.now += SchemaCachePolicy.failureBackoff + 31
        harness.store.requested(in: nil)
        #expect(await harness.eventually { harness.columns("shop", "orders") == ["id", "paid_at"] })
    }

    @Test func oldColumnsThatAreRefusedDoNotKeepOthersOld() async {
        await server.set("leads", [column("id")], in: "crm")
        let harness = await harness()
        harness.list(["leads"], in: "crm")
        harness.publish("crm")
        await harness.store.load(columns: [key("leads", in: "crm")], databases: []).value
        await server.set("leads", [column("id"), column("new", 2)], in: "crm")
        harness.store.focus(on: nil, text: "")
        // `crm` sorts before `shop`.
        await server.refuseColumns { $0.database == "crm" }
        harness.now += SchemaCachePolicy.maxAge + 100
        harness.store.requested(in: nil)
        #expect(await harness.eventually { harness.columns("shop", "orders") == ["id", "paid_at"] })
        await harness.settle()
        let asked = await server.columnQueries.filter { $0.database == "crm" }.count
        harness.now += 31
        harness.store.requested(in: nil)
        await harness.settle()
        #expect(await server.columnQueries.filter { $0.database == "crm" }.count == asked, "not again within a minute")
        #expect(harness.columns("crm", "leads") == ["id"])
    }

    @Test func nothingReloadsAfterTheWindowClosed() async {
        let harness = await harness()
        harness.store.stop()
        let before = await server.columnQueries.count
        harness.now += SchemaCachePolicy.maxAge + 100
        harness.store.requested(in: nil)
        await harness.settle()
        #expect(await server.columnQueries.count == before)
    }
}

@Suite("Completion schema: background columns", .serialized)
@MainActor
struct CompletionPreloadTests {
    private func harness(_ server: CompletionSchemaServer, opensTableFiles: Bool = false) -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server, opensTableFiles: opensTableFiles)
        harness.store.setDatabases(["shop", "crm", "mysql"])
        return harness
    }

    @Test func startsOnceTheListHasLoadedNamedTablesFirst() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(5)])
        let harness = harness(server)
        harness.list((0..<5).map { "t\($0)" }, in: "shop")
        harness.store.focus(on: "shop", text: "SELECT * FROM t3 JOIN shop.T1 ON 1 = 1")
        #expect(await harness.eventually { harness.columns("shop", "t4") != nil })
        #expect(harness.listLoads == ["shop"], "the list is loaded too when it is not")
        #expect(await server.columnQueries.map(\.tables) == [["t1", "t3"], ["t0", "t2", "t4"]])
        #expect(await server.mostColumnQueriesInFlight == 1)
        #expect(await server.foreignKeyQueries.count == 1)
    }

    @Test func theEditorsTextIsReadInTheSessionsMode() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(3)])
        let harness = harness(server)
        harness.list(["t0", "t1", "t2"], in: "shop")
        harness.publish("shop")
        harness.store.focus(on: "shop", text: #"SELECT * FROM "t2""#, mode: SQLLexingMode(ansiQuotes: true))
        #expect(await harness.eventually { harness.columns("shop", "t0") != nil })
        #expect(await server.columnQueries.map(\.tables) == [["t2"], ["t0", "t1"]])
    }

    @Test func noTabNoLoadAndNeverASystemDatabase() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(3), "mysql": CompletionSchemaServer.numbered(3)])
        let harness = harness(server)
        harness.list(["t0"], in: "shop")
        harness.list(["t0"], in: "mysql")
        harness.publish("shop")
        harness.publish("mysql")
        harness.store.focus(on: nil, text: "")
        await harness.settle()
        harness.store.focus(on: "mysql", text: "SELECT * FROM t0")
        await harness.settle()
        harness.store.focus(on: "nowhere", text: "")
        await harness.settle()
        #expect(await server.columnQueries.isEmpty)
        #expect(await server.foreignKeyQueries.isEmpty)
    }

    @Test func eachBatchChangesTheVersionOnce() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(450)])
        let harness = harness(server)
        harness.list((0..<450).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        let version = harness.store.version
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { harness.columns("shop", "t449") != nil })
        await harness.settle()
        #expect(await server.columnQueries.map(\.tables.count) == [200, 200, 50])
        #expect(harness.store.version == version + 3)
    }

    @Test func twentyThousandTablesLoadTwoThousandAndTheRestOnDemand() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(20_000)])
        let harness = harness(server)
        harness.list((0..<20_000).map { "t\($0)" }, in: "shop")
        harness.store.focus(on: "shop", text: "SELECT * FROM t19999")
        #expect(await harness.eventually { harness.store.snapshot(currentDatabase: "shop").columnsByTable.count == ColumnPreloadPlan.tableLimit })
        await harness.settle()
        #expect(harness.store.snapshot(currentDatabase: "shop").columnsByTable.count == ColumnPreloadPlan.tableLimit)
        #expect(harness.columns("shop", "t19999") != nil)
        #expect(harness.columns("shop", "t15000") == nil)
        await harness.store.load(columns: [key("t15000")], databases: []).value
        #expect(harness.columns("shop", "t15000") != nil)
        // Reloading the list does not start another two thousand.
        harness.publish("shop")
        await harness.settle()
        #expect(harness.store.snapshot(currentDatabase: "shop").columnsByTable.count == ColumnPreloadPlan.tableLimit + 1)
    }

    @Test func aRequestIsNotQueuedBehindTheBackgroundLoad() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(600)])
        let harness = harness(server)
        harness.list((0..<600).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        await server.hold { $0.tables.count > 1 }
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.heldQueries.count == 1 })
        // Both a table further back in the queue and one in the batch that is stuck right now.
        await harness.store.load(columns: [key("t599")], databases: []).value
        await harness.store.load(columns: [key("t0")], databases: []).value
        #expect(harness.columns("shop", "t599") != nil && harness.columns("shop", "t0") != nil)
        #expect(await server.heldQueries.count == 1)
        await server.stopHolding()
        await server.release()
        #expect(await harness.eventually { harness.columns("shop", "t598") != nil })
    }

    @Test func theNextBatchWaitsForARequestsQuery() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(400), "crm": ["leads": [column("id")]]])
        let harness = harness(server)
        harness.list((0..<400).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        await server.hold()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.heldQueries.count == 1 })
        let request = harness.store.load(columns: [key("leads", in: "crm")], databases: [])
        #expect(await harness.eventually { await server.heldQueries.count == 2 })
        await server.hold { $0.database == "crm" || $0.tables.count > 1 }
        await server.releaseFirst()
        await harness.settle()
        #expect(await server.heldQueries.map(\.database) == ["crm"], "the second batch has not started")
        await server.stopHolding()
        await server.release()
        await request.value
        #expect(await harness.eventually { harness.columns("shop", "t399") != nil })
    }

    @Test func serversThatOpenTableFilesGetAPauseBeforeEachBatch() async {
        let modern = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(400)])
        let old = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(400)])
        for (server, opensTableFiles) in [(modern, false), (old, true)] {
            let harness = harness(server, opensTableFiles: opensTableFiles)
            harness.list((0..<400).map { "t\($0)" }, in: "shop")
            harness.publish("shop")
            harness.store.focus(on: "shop", text: "")
            #expect(await harness.eventually { harness.columns("shop", "t399") != nil })
        }
        #expect(await modern.pauses.isEmpty)
        let pauses = await old.pauses
        #expect(pauses.count >= 2 && pauses.allSatisfy { $0 == .milliseconds(50) })
        #expect(await old.foreignKeyQueries.first?.tables == nil, "a database of ordinary size is asked as a whole")
    }

    @Test func foreignKeysOfAHugeDatabaseAreBoundedOnOldServers() async {
        let server = CompletionSchemaServer()
        let harness = harness(server, opensTableFiles: true)
        harness.list((0..<5_000).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.foreignKeyQueries.count == 1 })
        #expect(await server.foreignKeyQueries.first?.tables?.count == ColumnPreloadPlan.tableLimit)
    }

    @Test func anErrorStopsItUntilAMinuteLater() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(1_000)])
        let harness = harness(server)
        harness.list((0..<1_000).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        await server.refuseColumns(MySQLError(.timeout, "The statement did not finish within 30s"))
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.columnQueries.count == 1 })
        for _ in 0..<5 {
            harness.store.requested(in: "shop")
            harness.store.focus(on: "shop", text: "")
            harness.publish("shop")
        }
        await harness.settle()
        #expect(await server.columnQueries.count == 1)
        await server.refuseColumns(nil)
        harness.now += SchemaCachePolicy.failureBackoff + 1
        harness.store.requested(in: "shop")
        #expect(await harness.eventually { harness.columns("shop", "t999") != nil })
    }

    // One table the server cannot describe must not keep those after it from loading, minute after minute.
    @Test func aBatchRefusedForGoodIsSkipped() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(700)])
        let harness = harness(server)
        harness.list((0..<700).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        await server.refuseColumns { $0.tables.contains("t5") && $0.tables.count > 1 }
        harness.store.focus(on: "shop", text: "")
        for _ in 0..<3 {
            await harness.settle()
            harness.now += SchemaCachePolicy.failureBackoff + 31
            harness.store.requested(in: "shop")
        }
        #expect(await harness.eventually { harness.columns("shop", "t699") != nil })
        await harness.settle()
        #expect(harness.store.snapshot(currentDatabase: "shop").columnsByTable.count == 500)
        #expect(await server.columnQueries.filter { $0.tables.contains("t5") }.count == 1, "and it is not asked for every minute")
        // A request for one of its tables is a question of its own.
        await harness.store.load(columns: [key("t6")], databases: []).value
        #expect(harness.columns("shop", "t6") != nil)
    }

    @Test func aServerThatRefusesEverythingIsAskedLittle() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(2_000)])
        let harness = harness(server)
        harness.list((0..<2_000).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        await server.refuseColumns(refusal)
        harness.store.focus(on: "shop", text: "")
        await harness.settle()
        for _ in 0..<5 { harness.store.requested(in: "shop") }
        await harness.settle()
        #expect(await server.columnQueries.count == 2, "two in a row tell")
        await server.refuseColumns(nil)
        harness.now += SchemaCachePolicy.failureBackoff + 1
        harness.store.requested(in: "shop")
        #expect(await harness.eventually { harness.columns("shop", "t1999") != nil }, "tried again a minute later")
    }

    @Test func refusedForeignKeysDoNotStopTheColumns() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(3)])
        let harness = harness(server)
        harness.list(["t0", "t1", "t2"], in: "shop")
        harness.publish("shop")
        await server.refuseForeignKeys(refusal)
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { harness.columns("shop", "t2") != nil })
        for _ in 0..<5 { harness.store.requested(in: "shop") }
        await harness.settle()
        #expect(await server.foreignKeyQueries.count == 1, "not asked again on every key")
    }

    @Test func switchingTheDatabaseEndsTheOldLoadAfterItsQuery() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(1_000), "crm": ["leads": [column("id")]]])
        let harness = harness(server)
        harness.list((0..<1_000).map { "t\($0)" }, in: "shop")
        harness.list(["leads"], in: "crm")
        harness.publish("shop")
        harness.publish("crm")
        await server.hold { $0.database == "shop" }
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.heldQueries.count == 1 })
        harness.store.focus(on: "crm", text: "")
        await harness.settle()
        #expect(await server.columnQueries.count == 1, "one query at a time")
        await server.stopHolding()
        await server.release()
        #expect(await harness.eventually { harness.columns("crm", "leads") != nil })
        await harness.settle()
        #expect(await server.columnQueries.map(\.database) == ["shop", "crm"], "the old database's other batches never run")
        #expect(harness.columns("shop", "t0") != nil, "what its last query read is kept")
        // Back again: it goes on where it stopped.
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { harness.columns("shop", "t999") != nil })
        #expect(await server.mostColumnQueriesInFlight == 1)
    }

    @Test func switchingToADatabaseWhoseListIsNotLoadedYet() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(400), "crm": ["leads": [column("id")]]])
        let harness = harness(server)
        harness.list((0..<400).map { "t\($0)" }, in: "shop")
        harness.list(["leads"], in: "crm")
        harness.publish("shop")
        await server.hold { $0.database == "shop" }
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.heldQueries.count == 1 })
        harness.store.focus(on: "crm", text: "")
        await server.stopHolding()
        await server.release()
        #expect(await harness.eventually { harness.columns("crm", "leads") != nil })
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { harness.columns("shop", "t399") != nil }, "an ended load does not block the next one")
    }

    @Test func closingTheLastTabEndsIt() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(1_000)])
        let harness = harness(server)
        harness.list((0..<1_000).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        await server.hold()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.heldQueries.count == 1 })
        harness.store.focus(on: nil, text: "")
        await server.stopHolding()
        await server.release()
        await harness.settle()
        #expect(await server.columnQueries.count == 1)
        #expect(await server.cancelledQueries == 0, "killing a query costs the server more than finishing it")
    }

    @Test(arguments: [false, true])
    func stoppingCancelsTheRunningQuery(theServerAnswersAnyway: Bool) async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(1_000)])
        if theServerAnswersAnyway { await server.answerCancelledQueries() }
        let harness = harness(server)
        harness.list((0..<1_000).map { "t\($0)" }, in: "shop")
        harness.publish("shop")
        await server.hold()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.heldQueries.count == 1 })
        harness.store.stop()
        await server.release()
        await harness.settle()
        #expect(await server.cancelledQueries == 1)
        #expect(await server.columnQueries.count == 1)
        #expect(harness.columns("shop", "t0") == nil)
    }

    @Test func aTableDroppedBetweenListAndColumnsIsLeftAlone() async {
        let server = CompletionSchemaServer(tables: ["shop": CompletionSchemaServer.numbered(3)])
        let harness = harness(server)
        harness.list(["t0", "gone", "t2"], in: "shop")
        harness.publish("shop")
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { harness.columns("shop", "t2") != nil })
        await harness.settle()
        harness.publish("shop")
        await harness.settle()
        #expect(await server.columnQueries.count == 1, "it is not asked for again at once")
        #expect(harness.columns("shop", "gone") == nil)
    }

    @Test func ddlDuringTheLoadReadsItsTableAgain() async {
        let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id")], "customers": [column("id")]]])
        let harness = harness(server)
        harness.list(["orders", "customers"], in: "shop")
        harness.publish("shop")
        await server.hold()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.heldQueries.count == 1 })
        await server.set("orders", [column("id"), column("paid_at", 2)], in: "shop")
        harness.store.schemaDidChange(SchemaChange(sql: "ALTER TABLE orders ADD COLUMN paid_at DATETIME", currentDatabase: "shop"))
        harness.publish("shop")
        await server.stopHolding()
        await server.release()
        #expect(await harness.eventually { harness.columns("shop", "orders") == ["id", "paid_at"] })
        #expect(harness.columns("shop", "customers") == ["id"])
    }
}

@Suite("Completion schema: relationships", .serialized)
@MainActor
struct CompletionRelationshipTests {
    private let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id")], "customers": [column("id")]], "crm": ["leads": [column("id")]]])

    private func harness() -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server)
        harness.store.setDatabases(["shop", "crm"])
        harness.list(["orders", "customers"], in: "shop")
        harness.list(["leads"], in: "crm")
        harness.publish("shop")
        harness.publish("crm")
        return harness
    }

    private func inferred(_ confidence: Int) -> SchemaRelationship {
        SchemaRelationship(from: key("orders"), fromColumns: ["customer_id"], to: key("customers"), toColumns: ["id"], confidence: confidence)
    }

    private func relationships(_ harness: CompletionSchemaHarness, _ table: String) -> [SchemaRelationship]? {
        harness.store.snapshot(currentDatabase: "shop").relationshipsByTable[key(table)]
    }

    @Test func declaredAndKnownMergeUnderBothTables() async {
        await server.setKeys(["orders": [ForeignKeyInfo(name: "fk", columns: ["customer_id"], referencedSchema: "shop", referencedTable: "customers",
                                                        referencedColumns: ["id"]),
                                         ForeignKeyInfo(name: "fk2", columns: ["lead_id"], referencedSchema: "crm", referencedTable: "leads",
                                                        referencedColumns: ["id"])]], in: "shop")
        await server.setKnown(KnownRelationships(file: nil, relationships: [inferred(60)]))
        let harness = harness()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { relationships(harness, "orders")?.count == 2 })
        await harness.settle()
        #expect(relationships(harness, "customers") == [inferred(100)], "the declared key wins over the inferred one")
        #expect(harness.store.snapshot(currentDatabase: "shop").relationshipsByTable[key("leads", in: "crm")]?.count == 1)
    }

    @Test func aChangedKnowledgeFileIsReadAgain() async {
        let harness = harness()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await server.knowledgeReads == 1 })
        await server.setKnown(KnownRelationships(file: nil, relationships: [inferred(60)]))
        for _ in 0..<10 { harness.store.requested(in: "shop") }
        await harness.settle()
        #expect(await server.knowledgeReads == 1, "not looked at on every key")
        harness.now += CompletionRelationships.knowledgeCheckInterval
        harness.store.requested(in: "shop")
        #expect(await harness.eventually { relationships(harness, "orders") == [inferred(60)] })
        await server.setKnown(KnownRelationships(file: nil, relationships: []))
        harness.now += CompletionRelationships.knowledgeCheckInterval
        harness.store.requested(in: "shop")
        #expect(await harness.eventually { relationships(harness, "orders") == nil }, "rejected in the app, gone from completion")
    }

    @Test func anUnchangedReloadIsNoChange() async {
        await server.setKnown(KnownRelationships(file: nil, relationships: [inferred(60)]))
        let harness = harness()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { relationships(harness, "orders") != nil })
        await harness.settle()
        let version = harness.store.version
        harness.now += CompletionRelationships.knowledgeCheckInterval
        harness.store.requested(in: "shop")
        await harness.settle()
        #expect(harness.store.version == version)
    }
}

@Suite("Serial background work", .serialized)
@MainActor
struct SerialBackgroundWorkTests {
    private actor Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        func pass() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
        func open() {
            isOpen = true
            for continuation in waiting { continuation.resume() }
            waiting = []
        }
    }

    private func settle() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func onePieceAtATimeAndOnlyTheNewestCounts() async {
        let work = SerialBackgroundWork()
        let gate = Gate()
        var log: [String] = []
        work.start { piece in
            log.append("a")
            await gate.pass()
            log.append(work.isCurrent(piece) ? "a goes on" : "a ends")
        }
        await settle()
        work.start { _ in log.append("b") }
        work.start { _ in log.append("c") }
        await settle()
        #expect(log == ["a"])
        #expect(work.isRunning)
        await gate.open()
        await settle()
        #expect(log == ["a", "a ends", "c"], "b was replaced before it began")
        #expect(!work.isRunning)
    }

    @Test func cancelledWhileQueuedItNeverBegins() async {
        let work = SerialBackgroundWork()
        let gate = Gate()
        var log: [String] = []
        work.start { _ in
            log.append("running")
            await gate.pass()
        }
        await settle()
        work.start { _ in log.append("queued") }
        work.cancel()
        #expect(!work.isRunning)
        await gate.open()
        await settle()
        #expect(log == ["running"])
        work.start { _ in log.append("later") }
        await settle()
        #expect(log == ["running", "later"], "cancelling blocks nothing that comes after")
        #expect(!work.isRunning)
    }

    @Test func cancelledWhileRunningItsStepIsCancelledOnceOrTwice() async {
        for times in 1...2 {
            let work = SerialBackgroundWork()
            let gate = Gate()
            var wasCancelled: Bool?
            var wentOn: Bool?
            work.start { piece in
                await gate.pass()
                wasCancelled = Task.isCancelled
                wentOn = work.isCurrent(piece)
            }
            await settle()
            for _ in 0..<times { work.cancel() }
            #expect(!work.isRunning)
            await gate.open()
            await settle()
            #expect(wasCancelled == true && wentOn == false)
        }
    }

    @Test func cancellingNothingIsHarmless() async {
        let work = SerialBackgroundWork()
        work.cancel()
        work.end()
        work.cancel()
        var log: [String] = []
        work.start { _ in log.append("a") }
        await settle()
        #expect(log == ["a"])
        #expect(!work.isRunning)
    }

    @Test func anEndedPieceIsNotRunningAndDoesNotBlockTheNext() async {
        let work = SerialBackgroundWork()
        let gate = Gate()
        var log: [String] = []
        work.start { _ in await gate.pass() }
        await settle()
        work.end()
        #expect(!work.isRunning)
        await gate.open()
        await settle()
        work.start { _ in log.append("next") }
        await settle()
        #expect(log == ["next"])
    }
}

@testable import CcinnMysqlKit
import Foundation
import MySQLKit
import Testing
@testable import CcinnMysql

private func key(_ table: String, in database: String = "shop") -> TableKey { TableKey(database: database, table: table) }

/// Columns are prepared in their database's index off the main actor and before they are published, so no list pays for
/// it in a key event.
@Suite("Completion schema: preparing columns", .serialized)
@MainActor
struct CompletionPreparationTests {
    private let server = CompletionSchemaServer(tables: ["shop": ["orders": [column("id")], "customers": [column("id")]], "crm": ["leads": [column("id")]]])
    private let gate = PreparationGate()

    private func harness(preparing: Bool = true) -> CompletionSchemaHarness {
        let harness = CompletionSchemaHarness(server, prepare: preparing ? gate.preparation : nil)
        harness.store.setDatabases(["shop", "crm"])
        harness.list(["orders", "customers"], in: "shop")
        harness.list(["leads"], in: "crm")
        harness.publish("shop")
        harness.publish("crm")
        return harness
    }

    private func index(_ harness: CompletionSchemaHarness, _ database: String = "shop") -> SchemaIndex? {
        harness.store.snapshot(currentDatabase: database).indexes[database]
    }

    private func isPrepared(_ table: String, _ harness: CompletionSchemaHarness) -> Bool {
        index(harness)?.preparedColumns(ofLowercased: table) != nil
    }

    @Test func aRequestsColumnsArePreparedBeforeTheyArePublished() async {
        let harness = harness()
        await gate.hold()
        let loading = harness.store.load(columns: [key("orders")], databases: [])
        #expect(await harness.eventually { await gate.held == 1 })
        let version = harness.store.version
        await harness.settle()
        #expect(harness.columns("shop", "orders") == nil, "not published while it is being prepared")
        #expect(harness.store.version == version)
        await gate.release()
        await loading.value
        #expect(harness.columns("shop", "orders") == ["id"])
        #expect(harness.store.version == version + 1)
        #expect(isPrepared("orders", harness))
        #expect(await gate.calls == [PreparationGate.Call(database: "shop", tables: ["orders"])], "its own database only")
        #expect(await !gate.ranOnTheMainThread)
    }

    @Test func aBackgroundBatchIsPreparedBeforeItIsPublished() async {
        let harness = harness()
        await gate.hold()
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await gate.held == 1 })
        await harness.settle()
        #expect(harness.columns("shop", "orders") == nil)
        await gate.release()
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
        #expect(isPrepared("orders", harness) && isPrepared("customers", harness))
        #expect(await gate.calls.map(\.tables) == [["customers", "orders"]], "once for the batch")
        #expect(await !gate.ranOnTheMainThread)
    }

    @Test func withoutATestInBetweenTheRealIndexIsPrepared() async {
        let harness = harness(preparing: false)
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(isPrepared("orders", harness))
        #expect(!isPrepared("customers", harness))
    }

    @Test func closingWhilePreparingPublishesNothing() async {
        let harness = harness()
        await gate.hold()
        let loading = harness.store.load(columns: [key("orders")], databases: [])
        harness.store.focus(on: "shop", text: "")
        #expect(await harness.eventually { await gate.held >= 1 })
        let version = harness.store.version
        harness.store.stop()
        await gate.release()
        await loading.value
        await harness.settle()
        #expect(harness.store.version == version)
        #expect(harness.columns("shop", "orders") == nil)
        #expect(await gate.expired == 0)
    }

    @Test func aRequestCancelledWhilePreparingStillFillsTheCache() async {
        let harness = harness()
        await gate.hold()
        let loading = harness.store.load(columns: [key("orders")], databases: [])
        #expect(await harness.eventually { await gate.held == 1 })
        loading.cancel()
        await gate.release()
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
    }

    @Test func leavingTheDatabaseWhilePreparingKeepsTheBatchAndStartsNoOther() async {
        await server.set("extra", [column("id")], in: "shop")
        let harness = harness()
        await gate.hold()
        harness.store.focus(on: "shop", text: "SELECT * FROM orders")
        #expect(await harness.eventually { await gate.held == 1 })
        harness.store.focus(on: nil, text: "")
        await gate.release()
        #expect(await harness.eventually { harness.columns("shop", "orders") != nil })
        await harness.settle()
        #expect(await server.columnQueries.map(\.tables) == [["orders"]])
    }

    @Test func columnsAlteredWhilePreparingAreNotPublished() async {
        let harness = harness()
        await gate.hold()
        let loading = harness.store.load(columns: [key("orders"), key("customers")], databases: [])
        #expect(await harness.eventually { await gate.held == 1 })
        await server.set("orders", [column("id"), column("paid_at", 2)], in: "shop")
        harness.store.schemaDidChange(SchemaChange(sql: "ALTER TABLE orders ADD COLUMN paid_at DATETIME", currentDatabase: "shop"))
        await gate.release()
        await loading.value
        #expect(harness.columns("shop", "orders") == nil)
        #expect(harness.columns("shop", "customers") == ["id"])
        await harness.store.load(columns: [key("orders")], databases: []).value
        #expect(harness.columns("shop", "orders") == ["id", "paid_at"])
        #expect(index(harness)?.preparedColumns(ofLowercased: "orders")?.items.map(\.label) == ["id", "paid_at"], "prepared anew")
    }

    @Test func aNewListsIndexIsPreparedWithWhatIsCachedBeforeItIsPublished() async {
        let harness = harness()
        await harness.store.load(columns: [key("orders"), key("leads", in: "crm")], databases: []).value
        let old = index(harness)
        await gate.hold()
        let objects = harness.objectLists["shop"] ?? []
        let preparing = Task { await harness.store.prepareList(of: "shop", objects: objects) }
        #expect(await harness.eventually { await gate.held == 1 })
        #expect(index(harness) === old, "the old list serves meanwhile")
        await gate.release()
        let list = await preparing.value
        #expect(list.index.preparedColumns(ofLowercased: "orders") != nil)
        harness.store.objectsDidLoad(list)
        #expect(index(harness) === list.index)
        #expect(isPrepared("orders", harness))
        #expect(await gate.calls.last == PreparationGate.Call(database: "shop", tables: ["orders"]), "not the other database's")
        #expect(await !gate.ranOnTheMainThread)
    }

    @Test func aListWithNothingCachedIsNotDelayed() async {
        let harness = harness()
        await gate.hold()
        _ = await harness.store.prepareList(of: "shop", objects: harness.objectLists["shop"] ?? [])
        #expect(await gate.calls.isEmpty)
    }

    @Test func columnsThatArriveWhileAListIsPreparedAreInItsIndexToo() async {
        let harness = harness()
        await harness.store.load(columns: [key("orders")], databases: []).value
        await gate.hold { $0.tables == ["orders"] }
        let objects = harness.objectLists["shop"] ?? []
        let preparing = Task { await harness.store.prepareList(of: "shop", objects: objects) }
        #expect(await harness.eventually { await gate.held == 1 })
        await harness.store.load(columns: [key("customers")], databases: []).value
        #expect(harness.columns("shop", "customers") == ["id"], "published while the list was still being prepared")
        await gate.release()
        let list = await preparing.value
        #expect(list.index.preparedColumns(ofLowercased: "orders") != nil)
        #expect(list.index.preparedColumns(ofLowercased: "customers") != nil)
        #expect(await gate.calls.last?.tables == ["customers", "orders"], "prepared again because the columns changed")
    }

    // A list that loads while columns are prepared, again and again, does not hold them back for ever.
    @Test func listsThatKeepArrivingDoNotHoldColumnsBack() async {
        let harness = harness()
        var lists = 0
        await gate.hold()
        let loading = harness.store.load(columns: [key("orders")], databases: [])
        while lists < 10, harness.columns("shop", "orders") == nil, await harness.eventually({ await gate.held == 1 || harness.columns("shop", "orders") != nil }) {
            harness.publish("shop")
            lists += 1
            await gate.release()
            await gate.hold()
        }
        await gate.release()
        await loading.value
        #expect(harness.columns("shop", "orders") == ["id"])
        #expect(lists <= 4)
    }

    @Test func aListThatArrivesWhileColumnsArePreparedHasThemToo() async {
        let harness = harness()
        await gate.hold()
        let loading = harness.store.load(columns: [key("orders")], databases: [])
        #expect(await harness.eventually { await gate.held == 1 })
        harness.publish("shop")
        let new = index(harness)
        await gate.release()
        await loading.value
        #expect(index(harness) === new)
        #expect(isPrepared("orders", harness), "the index in use when they are published, not the one when they were asked for")
        #expect(await gate.calls.count == 2)
    }

    @Test func closingWhileAListIsPreparedPublishesNothing() async {
        let harness = harness()
        await harness.store.load(columns: [key("orders")], databases: []).value
        await gate.hold()
        let objects = harness.objectLists["shop"] ?? []
        let preparing = Task { await harness.store.prepareList(of: "shop", objects: objects) }
        #expect(await harness.eventually { await gate.held == 1 })
        let old = index(harness)
        let version = harness.store.version
        harness.store.stop()
        await gate.release()
        harness.store.objectsDidLoad(await preparing.value)
        #expect(harness.store.version == version)
        #expect(index(harness) === old)
    }
}

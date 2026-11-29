import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

private func column(_ name: String, _ ordinal: Int = 1) -> ColumnInfo {
    ColumnInfo(name: name, ordinal: ordinal, dataType: "int", columnType: "int", isNullable: true)
}

private func key(_ table: String, in database: String = "shop") -> TableKey { TableKey(database: database, table: table) }

private let start = Date(timeIntervalSince1970: 1_800_000_000)

@Suite("Completion column cache")
struct SchemaColumnCacheTests {
    @Test func storesWhatWasFoundAndRemembersWhatWasNot() {
        var cache = SchemaColumnCache()
        let changed = cache.store([key("orders"): [column("id")]], asked: [key("orders"), key("gone")], startedAt: cache.epoch, now: start)
        #expect(changed)
        #expect(cache.columns[key("orders")]?.map(\.name) == ["id"])
        #expect(!cache.needsLoad(key("orders"), now: start))
        #expect(!cache.needsLoad(key("gone"), now: start.addingTimeInterval(5)), "a missing table is left alone for a while")
        #expect(cache.needsLoad(key("gone"), now: start.addingTimeInterval(SchemaCachePolicy.failureBackoff + 1)))
        #expect(cache.needsLoad(key("customers"), now: start))
    }

    @Test func aReloadThatNoLongerFindsATableDropsIt() {
        var cache = SchemaColumnCache()
        _ = cache.store([key("orders"): [column("id")]], asked: [key("orders")], startedAt: cache.epoch, now: start)
        let changed = cache.store([:], asked: [key("orders")], startedAt: cache.epoch, now: start)
        #expect(changed)
        #expect(cache.columns.isEmpty)
    }

    @Test func anUnchangedReloadIsNoChange() {
        var cache = SchemaColumnCache()
        _ = cache.store([key("orders"): [column("id")]], asked: [key("orders")], startedAt: cache.epoch, now: start)
        let later = start.addingTimeInterval(SchemaCachePolicy.maxAge + 1)
        #expect(cache.stale(now: later) == [key("orders")])
        let changed = cache.store([key("orders"): [column("id")]], asked: [key("orders")], startedAt: cache.epoch, now: later)
        #expect(!changed)
        #expect(cache.stale(now: later).isEmpty, "it counts as loaded again")
    }

    @Test func aFailedReloadKeepsTheListAndIsNotRetriedAtOnce() {
        var cache = SchemaColumnCache()
        _ = cache.store([key("orders"): [column("id")]], asked: [key("orders")], startedAt: cache.epoch, now: start)
        let later = start.addingTimeInterval(SchemaCachePolicy.maxAge + 1)
        cache.recordFailure([key("orders"), key("customers")], .refused, startedAt: cache.epoch, now: later)
        #expect(cache.columns[key("orders")] != nil)
        #expect(cache.stale(now: later).isEmpty)
        #expect(!cache.needsLoad(key("customers"), now: later))
        #expect(cache.stale(now: later.addingTimeInterval(SchemaCachePolicy.failureBackoff + 1)) == [key("orders")])
    }

    // A load started before DDL answers with the old columns: they must not come back.
    @Test func aLoadStartedBeforeADropIsNotStored() {
        var cache = SchemaColumnCache()
        let before = cache.epoch
        cache.invalidate([key("orders")])
        let changed = cache.store([key("orders"): [column("old")], key("customers"): [column("id")]], asked: [key("orders"), key("customers")],
                                  startedAt: before, now: start)
        #expect(changed)
        #expect(cache.columns[key("orders")] == nil)
        #expect(cache.columns[key("customers")] != nil, "other tables of the same load are kept")
        #expect(cache.needsLoad(key("orders"), now: start), "not a miss either: it loads again")
        _ = cache.store([key("orders"): [column("new")]], asked: [key("orders")], startedAt: cache.epoch, now: start)
        #expect(cache.columns[key("orders")]?.map(\.name) == ["new"])
    }

    @Test func aLostConnectionSaysLittleAboutATable() {
        var cache = SchemaColumnCache()
        cache.recordFailure([key("orders")], .connection, startedAt: cache.epoch, now: start)
        cache.recordFailure([key("customers")], .refused, startedAt: cache.epoch, now: start)
        #expect(!cache.needsLoad(key("orders"), now: start.addingTimeInterval(SchemaCachePolicy.connectionBackoff - 1)))
        let soon = start.addingTimeInterval(SchemaCachePolicy.connectionBackoff + 1)
        #expect(cache.needsLoad(key("orders"), now: soon))
        #expect(!cache.needsLoad(key("customers"), now: soon), "the server said no")
        var again = cache
        again.recordFailure([key("orders")], .connection, startedAt: again.epoch, now: start)
        again.forgetConnectionFailures()
        #expect(again.needsLoad(key("orders"), now: start), "the connection is back")
        #expect(!again.needsLoad(key("customers"), now: start))
    }

    @Test func aFailureFromBeforeADropDoesNotDelayTheNextLoad() {
        var cache = SchemaColumnCache()
        let before = cache.epoch
        cache.invalidate([key("orders")])
        cache.recordFailure([key("orders"), key("customers")], .refused, startedAt: before, now: start)
        #expect(cache.needsLoad(key("orders"), now: start))
        #expect(!cache.needsLoad(key("customers"), now: start))
    }

    @Test func clearingDropsEverythingIncludingLoadsInFlight() {
        var cache = SchemaColumnCache()
        _ = cache.store([key("orders"): [column("id")]], asked: [key("orders"), key("gone")], startedAt: cache.epoch, now: start)
        let before = cache.epoch
        cache.removeAll()
        #expect(cache.columns.isEmpty)
        #expect(cache.needsLoad(key("gone"), now: start))
        let changed = cache.store([key("orders"): [column("id")]], asked: [key("orders")], startedAt: before, now: start)
        #expect(!changed)
        #expect(cache.columns.isEmpty)
    }

    @Test func manyInvalidationsStayBounded() {
        var cache = SchemaColumnCache()
        for index in 0..<30_000 { cache.invalidate([key("t\(index)")]) }
        #expect(cache.trackedInvalidations <= SchemaColumnCache.maxTrackedInvalidations)
        let before = cache.epoch
        _ = cache.store([key("orders"): [column("id")]], asked: [key("orders")], startedAt: before, now: start)
        #expect(cache.columns[key("orders")] != nil)
    }

    @Test func droppedDatabasesAreForgotten() {
        var cache = SchemaColumnCache()
        _ = cache.store([key("orders"): [column("id")], key("leads", in: "crm"): [column("id")]], asked: [key("orders"), key("leads", in: "crm")],
                        startedAt: cache.epoch, now: start)
        let dropped = cache.keep(databases: ["crm"])
        #expect(dropped)
        #expect(Set(cache.columns.keys) == [key("leads", in: "crm")])
        let droppedAgain = cache.keep(databases: ["crm"])
        #expect(!droppedAgain)
        #expect(cache.count(in: "CRM") == 1)
        #expect(cache.count(in: "shop") == 0)
    }

    // lower_case_table_names=0: `Orders` and `orders` are two tables, one completion key.
    @Test func tablesThatDifferOnlyByCaseOfferEveryColumnOnce() {
        let byKey = SchemaColumnCache.byKey(["Orders": [column("id"), column("Legacy", 2)], "orders": [column("ID"), column("total", 2)]],
                                            database: "Shop", preferred: { $0 == "orders" ? "orders" : nil })
        #expect(byKey[key("orders")]?.map(\.name) == ["ID", "total", "Legacy"], "the listed table first, then what only the other has")
    }
}

@Suite("Completion column preload plan")
struct ColumnPreloadPlanTests {
    private func index(_ count: Int, database: String = "shop") -> SchemaIndex {
        SchemaIndex(database: database, objects: (0..<count).map { SchemaSnapshot.ObjectEntry(name: "t\($0)", kind: .table) })
    }

    @Test func namedTablesComeFirstThenTheListInOrder() {
        let plan = ColumnPreloadPlan(index: index(5), named: [key("t3"), key("T1"), key("nowhere"), key("t2", in: "crm")], limit: 10) { _ in false }
        #expect(plan.named == ["t1", "t3"])
        #expect(plan.others == ["t0", "t2", "t4"])
    }

    @Test func knownTablesAndOtherObjectsAreLeftOut() {
        let objects: [SchemaSnapshot.ObjectEntry] = [.init(name: "orders", kind: .table), .init(name: "v_orders", kind: .view),
                                                     .init(name: "sp_close", kind: .procedure), .init(name: "orders_bi", kind: .trigger)]
        let plan = ColumnPreloadPlan(index: SchemaIndex(database: "shop", objects: objects), named: [], limit: 10) { $0 == key("orders") }
        #expect(plan.named.isEmpty)
        #expect(plan.others == ["v_orders"])
    }

    @Test func aHugeDatabaseIsCutAtTheLimitWithNamedTablesKept() {
        let plan = ColumnPreloadPlan(index: index(20_000), named: [key("t19999")], limit: ColumnPreloadPlan.tableLimit) { _ in false }
        #expect(plan.named == ["t19999"])
        #expect(plan.others.count == ColumnPreloadPlan.tableLimit - 1)
        let batches = plan.batches
        #expect(batches.first == ["t19999"], "what the editor names arrives before the rest")
        #expect(batches.allSatisfy { $0.count <= ColumnPreloadPlan.batchSize })
        #expect(batches.flatMap { $0 }.count == ColumnPreloadPlan.tableLimit)
    }

    @Test func noBudgetLoadsNothing() {
        #expect(ColumnPreloadPlan(index: index(5), named: [key("t1")], limit: 0) { _ in false }.batches.isEmpty)
        #expect(ColumnPreloadPlan(index: index(5), named: [key("t1")], limit: -3) { _ in false }.batches.isEmpty)
        #expect(ColumnPreloadPlan(index: index(0), named: [], limit: 10) { _ in false }.batches.isEmpty)
    }

    @Test func tablesThatDifferOnlyByCaseAreBothLoaded() {
        let objects: [SchemaSnapshot.ObjectEntry] = [.init(name: "Orders", kind: .table), .init(name: "orders", kind: .table)]
        let plan = ColumnPreloadPlan(index: SchemaIndex(database: "shop", objects: objects), named: [key("orders")], limit: 10) { _ in false }
        #expect(plan.named == ["Orders", "orders"])
    }
}

@Suite("Names a SQL text uses")
struct SQLMentionedNamesTests {
    @Test func findsTablesQualifiedOrNot() {
        let found = SQLMentionedNames(sql: "SELECT o.id FROM orders o JOIN `crm`.`Leads` l ON l.id = o.lead_id", currentDatabase: "shop")
        #expect(found.tables.isSuperset(of: [key("orders"), key("leads", in: "crm")]))
        #expect(found.databases.contains("crm"))
    }

    // `FROM crm.` names a database before it names a table.
    @Test func aNameBeforeADotMayBeADatabase() {
        for sql in ["SELECT * FROM crm.", "SELECT * FROM `crm`. WHERE 1", "SELECT crm.", "SELECT * FROM crm.leads"] {
            #expect(SQLMentionedNames(sql: sql, currentDatabase: "shop").databases == ["shop", "crm"], "\(sql)")
        }
        #expect(SQLMentionedNames(sql: "SELECT * FROM crm", currentDatabase: "shop").databases == ["shop"])
    }

    @Test func longTextIsCutNotSkipped() {
        let text = "SELECT * FROM orders;\n" + String(repeating: "SELECT 1;\n", count: 100_000) + "SELECT * FROM customers"
        let found = SQLMentionedNames(sql: text, currentDatabase: "shop", maxLength: 1_000)
        #expect(found.tables.contains(key("orders")))
        #expect(!found.tables.contains(key("customers")))
    }

    @Test func anyTextIsSafe() {
        for text in ["", ".", "`", "a.", "a.b.c.d.", "'", "/*! x", "😀.😀", String(repeating: "a.", count: 5_000)] {
            _ = SQLMentionedNames(sql: text, currentDatabase: "shop", maxLength: 3)
            _ = SQLMentionedNames(sql: text, currentDatabase: nil)
        }
    }
}

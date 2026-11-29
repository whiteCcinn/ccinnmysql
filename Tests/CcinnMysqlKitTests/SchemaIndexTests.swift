import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// What a database load prepares once for every completion since (design D4).
@Suite("Schema index")
struct SchemaIndexTests {
    static let objects: [SchemaSnapshot.ObjectEntry] = [
        .init(name: "orders", kind: .table, comment: "Placed orders"), .init(name: "t10", kind: .table), .init(name: "t2", kind: .table),
        .init(name: "Order", kind: .table), .init(name: "v_paid", kind: .view), .init(name: "seq_id", kind: .sequence),
        .init(name: "settle", kind: .procedure), .init(name: "tax_of", kind: .function), .init(name: "trg_bi", kind: .trigger),
        .init(name: "nightly", kind: .event),
        // A procedure may have a table's name.
        .init(name: "t2", kind: .procedure),
    ]

    private static func column(_ name: String, _ type: String = "int", key: String = "") -> ColumnInfo {
        ColumnInfo(name: name, ordinal: 1, dataType: type, columnType: type, isNullable: true, columnKey: key)
    }

    @Test func objectsAreSortedByWhatTheyAreInNaturalOrder() {
        let index = SchemaIndex(database: "shop", objects: Self.objects)
        #expect(index.tables.items.map(\.label) == ["order", "orders", "seq_id", "t2", "t10"].map { $0 == "order" ? "Order" : $0 })
        #expect(index.views.items.map(\.label) == ["v_paid"])
        #expect(index.procedures.items.map(\.label) == ["settle", "t2"])
        #expect(index.functions.items.map(\.label) == ["tax_of"])
        #expect(index.tables.items.first { $0.label == "Order" }?.insertText == "`Order`")
        #expect(index.tables.items.first { $0.label == "orders" }?.documentation == "Placed orders")
        #expect(index.tables.items.allSatisfy { $0.kind == .table })
        #expect(index.views.items.allSatisfy { $0.kind == .view })
    }

    @Test func relationsAreFoundCaseInsensitivelyAndNeverRoutines() {
        let index = SchemaIndex(database: "shop", objects: Self.objects)
        #expect(index.relation(named: "ORDERS")?.name == "orders")
        #expect(index.relation(named: "V_Paid")?.name == "v_paid")
        #expect(index.relation(named: "settle") == nil)
        #expect(index.relation(named: "T2")?.kind == .table)
        #expect(index.relation(named: "nope") == nil)
        #expect(index.object(named: "settle")?.kind == .procedure)
    }

    @Test func columnsArePreparedPerLoadedTableOfTheDatabase() throws {
        let index = SchemaIndex(database: "Shop", objects: Self.objects)
        let columns = [TableKey(database: "shop", table: "orders"): [Self.column("id"), Self.column("city")],
                       TableKey(database: "shop", table: "gone"): [Self.column("x")],
                       TableKey(database: "ads", table: "orders"): [Self.column("y")],
                       TableKey(database: "shop", table: "T10"): [Self.column("key")]]
        let directory = index.columnDirectory(columns)
        #expect(directory.entries.map(\.table) == ["orders", "t10"], "tables that exist, in natural order")
        let orders = try #require(directory.entries.first)
        #expect(orders.columns.items.map(\.label) == ["id", "city"], "table order")
        #expect(orders.columns.items.map(\.detail) == ["int · orders", "int · orders"])
        #expect(directory.entries[1].columns.items.map(\.insertText) == ["`key`"])
    }

    @Test func columnsThatDidNotChangeAreNotPreparedAgain() {
        let index = SchemaIndex(database: "shop", objects: Self.objects)
        var columns = [TableKey(database: "shop", table: "orders"): [Self.column("id")], TableKey(database: "shop", table: "t2"): [Self.column("id")]]
        let first = index.columnDirectory(columns)
        #expect(index.columnDirectory(columns) === first)
        columns[TableKey(database: "shop", table: "t2")] = [Self.column("id"), Self.column("city")]
        let second = index.columnDirectory(columns)
        #expect(second !== first)
        #expect(second.entries[0].columns === first.entries[0].columns)
        #expect(second.entries[1].columns.items.map(\.label) == ["id", "city"])
        columns[TableKey(database: "shop", table: "orders")] = nil
        #expect(index.columnDirectory(columns).entries.map(\.table) == ["t2"])
    }

    @Test func aDirectoryIsBounded() {
        let names = (0..<300).map { "t\($0)" }
        let index = SchemaIndex(database: "shop", objects: names.map { .init(name: $0, kind: .table) })
        let wide = (0..<100).map { Self.column("c\($0)") }
        let columns = Dictionary(uniqueKeysWithValues: names.map { (TableKey(database: "shop", table: $0), wide) })
        let total = index.columnDirectory(columns).entries.reduce(0) { $0 + $1.columns.items.count }
        #expect(total <= ColumnDirectory.maxColumns)
        #expect(total > ColumnDirectory.maxColumns - 100)
    }

    @Test func buildingAnIndexStaysLinear() async {
        let growth = await measureGrowth(size: 100, repeats: 12, make: { count in
            (0..<count).map { SchemaSnapshot.ObjectEntry(name: "tbl_\($0 % 97)_report_\($0)", kind: .table) }
        }, run: { SchemaIndex(database: "big", objects: $0).tables.items.count })
        #expect(growth.isLinear, "\(growth)")
    }
}

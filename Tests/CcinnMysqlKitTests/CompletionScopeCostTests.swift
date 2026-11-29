import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// What resolving a statement's columns costs (engine review 1): each derived or common table is resolved once per
/// request, however many outputs and sources refer to it.
@Suite("Completion scope cost")
struct CompletionScopeCostTests {
    private static func column(_ name: String) -> ColumnInfo { CompletionFixture.column(name) }

    /// `w` has `columns` columns, `t0`, `t1`, … 20 each.
    private static func schema(columns: Int = 200, tables: Int = 0) -> SchemaSnapshot {
        var byTable: [TableKey: [ColumnInfo]] = [:]
        byTable[TableKey(database: "s", table: "w")] = (0..<columns).map { column("z\($0)") }
        for table in 0..<tables {
            byTable[TableKey(database: "s", table: "t\(table)")] = (0..<20).map { column("c\(table)_\($0)") }
        }
        let names = ["w"] + (0..<tables).map { "t\($0)" }
        return SchemaSnapshot(currentDatabase: "s", databases: ["s"], objectsByDatabase: ["s": names.map { .init(name: $0, kind: .table) }],
                              columnsByTable: byTable)
    }

    private struct Statement: Sendable {
        let text: String
        let cursor: Int
        let schema: SchemaSnapshot

        /// `|` marks the cursor.
        init(_ marked: String, _ schema: SchemaSnapshot) {
            cursor = (marked as NSString).range(of: "|").location
            text = marked.replacingOccurrences(of: "|", with: "")
            self.schema = schema
        }

        func complete() -> CompletionResult { CompletionEngine.complete(text: text, cursor: cursor, schema: schema) }
    }

    private static func list(_ count: Int, _ item: (Int) -> String) -> String { (0..<count).map(item).joined(separator: ", ") }

    /// `count` outputs over `count / 10` sources that are one common table. `named` outputs are its columns; the others are
    /// nobody's, so they are looked for in every source.
    private static func overCommonTable(_ count: Int, named: Bool = false) -> Statement {
        let outputs = list(count) { named ? "z\($0)" : "y\($0)" }
        let sources = list(max(1, count / 10)) { "v v\($0)" }
        return Statement("WITH v AS (SELECT * FROM w), q AS (SELECT \(outputs) FROM \(sources)) SELECT | FROM q", schema())
    }

    @Test func columnsOfACommonTableAreResolvedOnce() {
        let columns = Self.overCommonTable(20, named: true).complete().items.filter { $0.kind == .column }
        #expect(columns.map(\.label) == (0..<20).map { "z\($0)" })
        #expect(columns.allSatisfy { $0.detail == "int · q" })
    }

    @Test func outputsOverOneCommonTableStayLinear() async {
        let growth = await measureGrowth(size: 40, make: { Self.overCommonTable($0) }, run: { $0.complete().items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func derivedTablesOfDerivedTablesStayLinear() async {
        let growth = await measureGrowth(size: 100, make: { count -> Statement in
            let inner = Self.list(count) { "\($0) AS a\($0)" }
            let outer = Self.list(count) { "a\($0)" }
            return Statement("SELECT | FROM (SELECT \(outer) FROM (SELECT \(inner)) d) e", Self.schema(columns: 1))
        }, run: { $0.complete().items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    /// One statement reads `count` tables and names a column of each.
    @Test func plainNamesOverManyTablesStayLinear() async {
        let growth = await measureGrowth(size: 60, make: { count -> Statement in
            let outputs = Self.list(count) { "c\($0)_7" }
            let sources = Self.list(count) { "t\($0)" }
            return Statement("SELECT | FROM (SELECT \(outputs) FROM \(sources)) d", Self.schema(columns: 1, tables: count))
        }, run: { $0.complete().items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func chainsOfNamedColumnsStayLinear() async {
        let growth = await measureGrowth(size: 6, make: { count -> Statement in
            let names = Self.list(40) { "z\($0)" }
            let tables = (1...count).map { "v\($0) AS (SELECT \(names) FROM v\($0 - 1))" }.joined(separator: ", ")
            return Statement("WITH v0 AS (SELECT * FROM w), \(tables) SELECT | FROM v\(count)", Self.schema())
        }, run: { $0.complete().items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func renamedColumnsAndAliasesStayLinear() async {
        let growth = await measureGrowth(size: 100, make: { count -> Statement in
            let names = Self.list(count) { "r\($0)" }
            let numbers = Self.list(count) { "\($0)" }
            return Statement("WITH q AS (SELECT \(names) FROM (SELECT \(numbers)) AS d (\(names))) SELECT | FROM q", Self.schema(columns: 1))
        }, run: { $0.complete().items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func repeatedStarsStayLinear() async {
        let growth = await measureGrowth(size: 60, make: { count -> Statement in
            let stars = Self.list(count) { _ in "*" }
            let sources = Self.list(count) { "nosuch n\($0)" }
            return Statement("SELECT | FROM (SELECT \(stars) FROM \(sources)) d", Self.schema(columns: 1))
        }, run: { $0.complete().items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func repeatedStarsAreEachExpanded() {
        let items = Statement("SELECT | FROM (SELECT w.z0, *, * FROM w) d", Self.schema(columns: 3)).complete().items.filter { $0.kind == .column }
        #expect(items.map(\.label) == ["z0", "z1", "z2"], "each name once")
    }

    /// Every name is ambiguous, though only one column set is looked at.
    @Test func oneTableReadOftenIsAmbiguousEverywhere() {
        let items = Statement("SELECT | FROM w a, w b, w c JOIN w d USING (z0)", Self.schema(columns: 2)).complete().items.filter { $0.kind == .column }
        #expect(items.map(\.insertText) == ["a.z0", "a.z1", "b.z0", "b.z1", "c.z0", "c.z1", "d.z1"])
        let one = Statement("SELECT | FROM w c JOIN w d USING (z0)", Self.schema(columns: 2)).complete().items.filter { $0.kind == .column }
        #expect(one.map(\.insertText) == ["z0", "c.z1", "d.z1"])
    }

    /// 1,000 sources of one wide table: the list is bounded, and finding it must be too.
    @Test func readingOneWideTableOftenCostsItsColumnsOnce() async {
        let growth = await measureGrowth(size: 120, make: { count -> Statement in
            let sources = Self.list(count) { "w w\($0)" }
            return Statement("UPDATE \(sources) SET |", Self.schema(columns: 2_000))
        }, run: { $0.complete().items.count })
        #expect(growth.ratio < 4, "\(growth)")
    }

    @Test func aNameIsTheFirstSourcesThatHasIt() {
        let schema = SchemaSnapshot(currentDatabase: "s", databases: ["s"],
                                    objectsByDatabase: ["s": [.init(name: "a", kind: .table), .init(name: "b", kind: .table)]],
                                    columnsByTable: [TableKey(database: "s", table: "a"): [CompletionFixture.column("x", "bigint")],
                                                     TableKey(database: "s", table: "b"): [CompletionFixture.column("X", "date"), CompletionFixture.column("y", "json")]])
        let items = Statement("SELECT | FROM (SELECT x, Y, b.x AS bx FROM a, b) d", schema).complete().items.filter { $0.kind == .column }
        #expect(items.map(\.detail) == ["bigint · d", "json · d", "date · d"])
    }

    @Test func lateralAndSiblingBlocksKeepTheirOwnColumns() {
        let items = Statement("SELECT d.| FROM (SELECT z1 FROM w) d, (SELECT z2 FROM w) d2", Self.schema()).complete().items
        #expect(items.map(\.label) == ["z1"])
        #expect(Statement("SELECT d2.| FROM (SELECT z1 FROM w) d, (SELECT z2 FROM w) d2", Self.schema()).complete().items.map(\.label) == ["z2"])
    }
}

import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// Outlines written by hand, so scope rules are tested apart from the parser.
enum OutlineFixture {
    static func table(_ path: String..., alias: String? = nil, at range: Range<Int> = 0..<1, joined: Bool = false) -> SQLOutline.Source {
        SQLOutline.Source(kind: .table(path: path), alias: alias, columnAliases: nil, range: range, isJoined: joined)
    }

    static func derived(_ block: Int?, alias: String?, columns: [String]? = nil, at range: Range<Int> = 0..<1) -> SQLOutline.Source {
        SQLOutline.Source(kind: .derived(block: block), alias: alias, columnAliases: columns, range: range, isJoined: false)
    }

    static func column(_ path: String..., alias: String? = nil) -> SQLOutline.Output {
        SQLOutline.Output(value: .column(path: path), alias: alias, range: 0..<1)
    }

    static func star(_ qualifier: String...) -> SQLOutline.Output {
        SQLOutline.Output(value: .star(qualifier: qualifier), alias: nil, range: 0..<1)
    }

    static func expression(_ alias: String?, aggregate: Bool = false) -> SQLOutline.Output {
        SQLOutline.Output(value: .expression(hasAggregate: aggregate), alias: alias, range: 0..<1)
    }

    static func block(parent: Int? = nil, _ nesting: SQLOutline.Nesting = .statement, range: Range<Int> = 0..<1_000,
                      with commonTables: [SQLOutline.CommonTable] = [], from sources: [SQLOutline.Source] = [],
                      select outputs: [SQLOutline.Output] = [], verb: SQLOutline.Verb = .select) -> SQLOutline.Block {
        SQLOutline.Block(verb: verb, range: range, parent: parent, nesting: nesting, commonTables: commonTables, sources: sources,
                         outputs: outputs)
    }

    static func common(_ name: String, body: Int?, columns: [String]? = nil, recursive: Bool = false) -> SQLOutline.CommonTable {
        SQLOutline.CommonTable(name: name, columns: columns, body: body, range: 0..<1, isRecursive: recursive)
    }
}

/// A small shop and a second database, with keys, comments and relationships.
enum CompletionFixture {
    static func column(_ name: String, _ type: String = "int", key: String = "", nullable: Bool = true, extra: String = "",
                       comment: String? = nil) -> ColumnInfo {
        ColumnInfo(name: name, ordinal: 1, dataType: type.prefix { $0 != "(" }.lowercased(), columnType: type, isNullable: nullable,
                   columnKey: key, extra: extra, comment: comment)
    }

    static let orders: [ColumnInfo] = [
        column("id", "bigint", key: "PRI", nullable: false, extra: "auto_increment"), column("customer_id", "bigint", key: "MUL"),
        column("city", "varchar(32)", comment: "Delivery city"), column("status", "enum('new','paid','can''t ship')"),
        column("total", "decimal(12,2)"), column("total_with_tax", "decimal(12,2)", extra: "STORED GENERATED"),
    ]
    static let customers: [ColumnInfo] = [
        column("id", "bigint", key: "PRI", nullable: false, extra: "auto_increment"), column("name", "varchar(64)"),
        column("city", "varchar(32)"), column("referrer_id", "bigint"),
    ]
    static let orderItems: [ColumnInfo] = [
        column("order_id", "bigint", key: "PRI"), column("line_no", key: "PRI"), column("product_id"), column("quantity"),
    ]
    static let contacts: [ColumnInfo] = [column("id"), column("customer_id", "bigint"), column("email", "varchar(128)")]

    static let columns: [TableKey: [ColumnInfo]] = [
        TableKey(database: "shop", table: "orders"): orders, TableKey(database: "shop", table: "customers"): customers,
        TableKey(database: "shop", table: "order_items"): orderItems, TableKey(database: "crm", table: "contacts"): contacts,
    ]

    static let relationships: [SchemaRelationship] = [
        SchemaRelationship(from: TableKey(database: "shop", table: "orders"), fromColumns: ["customer_id"],
                           to: TableKey(database: "shop", table: "customers"), toColumns: ["id"], confidence: 100),
        SchemaRelationship(from: TableKey(database: "shop", table: "order_items"), fromColumns: ["order_id"],
                           to: TableKey(database: "shop", table: "orders"), toColumns: ["id"], confidence: 100),
        SchemaRelationship(from: TableKey(database: "crm", table: "contacts"), fromColumns: ["customer_id"],
                           to: TableKey(database: "shop", table: "customers"), toColumns: ["id"], confidence: 60),
        SchemaRelationship(from: TableKey(database: "shop", table: "customers"), fromColumns: ["referrer_id"],
                           to: TableKey(database: "shop", table: "customers"), toColumns: ["id"], confidence: 95),
    ]

    static func byTable(_ relationships: [SchemaRelationship]) -> [TableKey: [SchemaRelationship]] {
        var result: [TableKey: [SchemaRelationship]] = [:]
        for relationship in relationships {
            for key in Set([relationship.from, relationship.to]) { result[key, default: []].append(relationship) }
        }
        return result
    }

    static func objects(_ kind: ObjectKind, _ names: String...) -> [SchemaSnapshot.ObjectEntry] { objectList(kind, names) }

    static func objectList(_ kind: ObjectKind, _ names: [String]) -> [SchemaSnapshot.ObjectEntry] {
        names.map { SchemaSnapshot.ObjectEntry(name: $0, kind: kind) }
    }

    static let shop: [SchemaSnapshot.ObjectEntry] = [SchemaSnapshot.ObjectEntry(name: "orders", kind: .table, comment: "Placed orders")]
        + objects(.table, "customers", "order_items", "unloaded") + objects(.view, "v_paid") + objects(.procedure, "settle")
        + objects(.function, "tax_of")

    static let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop", "crm", "archive"],
                                       objectsByDatabase: ["shop": shop, "crm": objects(.table, "contacts", "leads")],
                                       columnsByTable: columns, relationshipsByTable: byTable(relationships))
}

/// Which sources a query block sees and which columns they have (design D2).
@Suite("Completion scope")
struct CompletionScopeTests {
    typealias Make = OutlineFixture

    private static func scope(_ blocks: SQLOutline.Block..., schema: SchemaSnapshot = CompletionFixture.schema) -> CompletionScope {
        CompletionScope(outline: SQLOutline(blocks: blocks), schema: schema)
    }

    private static func names(_ sources: [ScopeSource]) -> [String] { sources.map { $0.qualifier ?? "?" } }

    private static func columns(_ sources: [ScopeSource]) -> [[String]] { sources.map { $0.columns.list.map(\.name) } }

    // MARK: Visibility

    @Test func aSubquerySeesItsOwnSourcesThenTheEnclosingOnes() {
        var scope = Self.scope(Make.block(from: [Make.table("orders", alias: "o")]),
                               Make.block(parent: 0, .subquery, from: [Make.table("customers", alias: "c")]),
                               Make.block(parent: 0, .subquery, from: [Make.table("order_items", alias: "c")]))
        let sources = scope.visibleSources(of: 1)
        #expect(Self.names(sources) == ["c", "o"], "the sibling's c is another table")
        #expect(sources.map(\.level) == [0, 1])
        #expect(sources.first?.columns.column(named: "NAME")?.name == "name")
        #expect(Self.columns(scope.visibleSources(of: 2)).first == ["order_id", "line_no", "product_id", "quantity"])
    }

    @Test func derivedTablesAndCommonTablesSeeNothingOutside() {
        var scope = Self.scope(Make.block(with: [Make.common("recent", body: 1)], from: [Make.table("orders", alias: "o"), Make.derived(2, alias: "d")]),
                               Make.block(parent: 0, .commonTable, from: [Make.table("customers", alias: "c")]),
                               Make.block(parent: 0, .derivedTable, from: [Make.table("order_items", alias: "i")]),
                               Make.block(parent: 2, .subquery, from: [Make.table("contacts", alias: "t")]))
        #expect(Self.names(scope.visibleSources(of: 1)) == ["c"])
        #expect(Self.names(scope.visibleSources(of: 2)) == ["i"])
        #expect(Self.names(scope.visibleSources(of: 3)) == ["t", "i"], "up to the derived table, not beyond")
    }

    @Test func lateralSeesTheSourcesBeforeIt() {
        var scope = Self.scope(Make.block(from: [Make.table("orders", alias: "o", at: 10..<20), Make.derived(1, alias: "d", at: 30..<60),
                                                 Make.table("customers", alias: "c", at: 70..<80)]),
                               Make.block(parent: 0, .lateral, range: 31..<58, from: [Make.table("order_items", alias: "i", at: 40..<50)]))
        #expect(Self.names(scope.visibleSources(of: 1)) == ["i", "o"])
    }

    @Test func unionBranchesDoNotSeeEachOther() {
        var scope = Self.scope(Make.block(from: [Make.table("orders")]),
                               Make.block(parent: 0, .subquery, from: [Make.table("customers")]),
                               Make.block(parent: 0, .setOperationBranch(first: 1), from: [Make.table("order_items")]))
        #expect(Self.names(scope.visibleSources(of: 2)) == ["order_items", "orders"], "the first branch's nesting applies")
    }

    @Test func onSeesOnlyTheSourcesBeforeIt() {
        var scope = Self.scope(Make.block(from: [Make.table("orders", at: 0..<5), Make.table("customers", at: 10..<15), Make.table("order_items", at: 30..<35)]))
        #expect(Self.names(scope.visibleSources(of: 0) { $0.range.upperBound <= 20 }) == ["orders", "customers"])
    }

    // MARK: Common tables

    @Test func commonTablesAreVisibleAfterTheirDefinition() {
        let scope = Self.scope(Make.block(with: [Make.common("a", body: 1), Make.common("b", body: 2), Make.common("c", body: nil)]),
                               Make.block(parent: 0, .commonTable), Make.block(parent: 0, .commonTable), Make.block(parent: 2, .subquery))
        #expect(scope.visibleCommonTables(in: 0).map(\.name) == ["a", "b", "c"])
        #expect(scope.visibleCommonTables(in: 1).map(\.name).isEmpty)
        #expect(scope.visibleCommonTables(in: 2).map(\.name) == ["a"])
        #expect(scope.visibleCommonTables(in: 3).map(\.name) == ["a"])
    }

    @Test func aRecursiveTableSeesItself() {
        var scope = Self.scope(Make.block(with: [Make.common("r", body: 1, recursive: true)], from: [Make.table("r")]),
                               Make.block(parent: 0, .commonTable, from: [Make.table("customers", alias: "c")],
                                          select: [Make.column("id"), Make.column("c", "referrer_id")]),
                               Make.block(parent: 0, .setOperationBranch(first: 1), from: [Make.table("r")], select: [Make.star()]))
        #expect(Self.columns(scope.visibleSources(of: 2)) == [["id", "referrer_id"]])
        #expect(Self.columns(scope.visibleSources(of: 0)) == [["id", "referrer_id"]])
        #expect(scope.missingColumns.isEmpty, "r is no table")
    }

    @Test func aTableThatReadsOnlyItselfHasNoColumns() {
        var scope = Self.scope(Make.block(with: [Make.common("r", body: 1, recursive: true)], from: [Make.table("r")]),
                               Make.block(parent: 0, .commonTable, from: [Make.table("r")], select: [Make.star()]))
        #expect(Self.columns(scope.visibleSources(of: 0)) == [[]])
    }

    @Test func aCommonTableHidesATableExceptInItsOwnBody() {
        var scope = Self.scope(Make.block(with: [Make.common("orders", body: 1)], from: [Make.table("ORDERS"), Make.table("shop", "orders", alias: "s")]),
                               Make.block(parent: 0, .commonTable, from: [Make.table("orders")], select: [Make.column("city")]))
        let sources = scope.visibleSources(of: 0)
        #expect(Self.columns(sources)[0] == ["city"])
        #expect(sources[0].table == nil)
        #expect(sources[1].columns.list.count == 6, "a qualified name is always the table")
        #expect(Self.columns(scope.visibleSources(of: 1))[0].count == 6, "not recursive: its body reads the table")
    }

    // MARK: Output columns

    @Test func starsExpandThroughSubqueriesAndTheSchema() {
        var scope = Self.scope(
            Make.block(with: [Make.common("c", body: 1)], from: [Make.derived(2, alias: "d")]),
            Make.block(parent: 0, .commonTable, from: [Make.table("customers")], select: [Make.star()]),
            Make.block(parent: 0, .derivedTable, from: [Make.table("c"), Make.table("order_items", alias: "i"), Make.table("orders", alias: "o")],
                       select: [Make.star("i"), Make.star("c"), Make.column("o", "total", alias: "amount"), Make.expression("n", aggregate: true),
                                Make.expression(nil)]))
        let sources = scope.visibleSources(of: 0)
        #expect(Self.columns(sources) == [["order_id", "line_no", "product_id", "quantity", "id", "name", "city", "referrer_id", "amount", "n"]])
        let amount = sources.first?.columns.column(named: "amount")
        #expect(amount?.info?.columnType == "decimal(12,2)")
        #expect(amount?.origin == ScopeColumn.Origin(table: TableKey(database: "shop", table: "orders"), column: "total"))
    }

    @Test func columnNamesRenameByPosition() {
        var scope = Self.scope(
            Make.block(with: [Make.common("c", body: 1, columns: ["a", "b"])], from: [Make.table("c"), Make.derived(2, alias: "d", columns: ["x"])]),
            Make.block(parent: 0, .commonTable, from: [Make.table("customers")], select: [Make.column("city"), Make.expression(nil)]),
            Make.block(parent: 0, .derivedTable, from: [Make.table("unloaded")], select: [Make.star()]))
        let sources = scope.visibleSources(of: 0)
        #expect(Self.columns(sources) == [["a", "b"], ["x"]])
        #expect(sources[0].columns.column(named: "a")?.info?.columnType == "varchar(32)")
    }

    @Test func tableFunctionsHaveTheirDeclaredColumns() {
        let source = SQLOutline.Source(kind: .function(name: "JSON_TABLE", columns: ["sku", "price"]), alias: "j", columnAliases: nil, range: 0..<1, isJoined: false)
        var scope = Self.scope(Make.block(from: [source]))
        #expect(Self.columns(scope.visibleSources(of: 0)) == [["sku", "price"]])
    }

    @Test func aColumnReturnedTwiceIsListedOnce() {
        var scope = Self.scope(Make.block(from: [Make.derived(1, alias: "d")]),
                               Make.block(parent: 0, .derivedTable, from: [Make.table("customers", alias: "a"), Make.table("customers", alias: "b")],
                                          select: [Make.star(), Make.column("a", "ID")]))
        #expect(Self.columns(scope.visibleSources(of: 0)) == [["id", "name", "city", "referrer_id"]])
    }

    // MARK: Missing schema

    @Test func tablesTheAnswerDependsOnAreReportedOnce() {
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop", "archive"],
                                    objectsByDatabase: ["shop": [.init(name: "a", kind: .table), .init(name: "b", kind: .table), .init(name: "c", kind: .table),
                                                                 .init(name: "p", kind: .procedure)]])
        var scope = Self.scope(
            Make.block(from: [Make.table("a"), Make.derived(1, alias: "d"), Make.derived(2, alias: "e"), Make.table("A", alias: "a2"), Make.table("nope"),
                              Make.table("archive", "old"), Make.table("nosuch", "t"), Make.table("p")]),
            Make.block(parent: 0, .derivedTable, from: [Make.table("b")], select: [Make.star()]),
            Make.block(parent: 0, .derivedTable, from: [Make.table("c")], select: [Make.column("x")]),
            schema: schema)
        let sources = scope.visibleSources(of: 0)
        #expect(scope.missingColumns == ["a", "b"].map { TableKey(database: "shop", table: $0) } + [TableKey(database: "archive", table: "old")],
                "not c: its only output is named; not tables and databases that do not exist")
        #expect(scope.missingDatabases == ["archive"])
        #expect(sources.map(\.isKnown) == [false, true, true, false, false, false, false, false])
    }

    @Test func withoutADatabaseNothingIsAskedFor() {
        var scope = Self.scope(Make.block(from: [Make.table("a")]), schema: SchemaSnapshot())
        #expect(Self.columns(scope.visibleSources(of: 0)) == [[]])
        #expect(scope.missingColumns.isEmpty)
        #expect(scope.missingDatabases.isEmpty)
    }

    // MARK: Bounds

    @Test func brokenOutlinesAreHarmless() {
        var scope = Self.scope(Make.block(with: [Make.common("x", body: 99)], from: [Make.table("x"), Make.derived(42, alias: "d"), Make.derived(nil, alias: "e"), Make.table()]),
                               Make.block(parent: 7, .subquery), Make.block(parent: 2, .setOperationBranch(first: 2), from: [Make.derived(2, alias: "self")], select: [Make.star()]),
                               Make.block(parent: 1, .setOperationBranch(first: 90)))
        for index in -1...5 {
            _ = scope.visibleSources(of: index)
            _ = scope.outputColumns(of: index)
            _ = scope.visibleCommonTables(in: index)
        }
        var empty = CompletionScope(outline: SQLOutline(blocks: []), schema: SchemaSnapshot())
        #expect(empty.visibleSources(of: 0).isEmpty)
    }

    /// Every common table returns the one before it twice: without names listed once, each would double.
    @Test func starsOfStarsDoNotMultiply() {
        var commonTables = [Make.common("t0", body: 1)]
        var blocks = [Make.block(parent: 0, .commonTable, from: [Make.table("customers")], select: [Make.star()])]
        for index in 1..<60 {
            commonTables.append(Make.common("t\(index)", body: index + 1))
            blocks.append(Make.block(parent: 0, .commonTable, from: [Make.table("t\(index - 1)", alias: "a"), Make.table("t\(index - 1)", alias: "b")],
                                     select: [Make.star(), Make.star("a")]))
        }
        let outline = SQLOutline(blocks: [Make.block(with: commonTables, from: [Make.table("t59")])] + blocks)
        var scope = CompletionScope(outline: outline, schema: CompletionFixture.schema)
        #expect(Self.columns(scope.visibleSources(of: 0)) == [["id", "name", "city", "referrer_id"]])
    }

    @Test func nestingDeeperThanTheBoundEnds() {
        var commonTables = [Make.common("t0", body: 1)]
        var blocks = [Make.block(parent: 0, .commonTable, from: [Make.table("customers")], select: [Make.star()])]
        for index in 1..<2_000 {
            commonTables.append(Make.common("t\(index)", body: index + 1))
            blocks.append(Make.block(parent: 0, .commonTable, from: [Make.table("t\(index - 1)")], select: [Make.star()]))
        }
        let outline = SQLOutline(blocks: [Make.block(with: commonTables, from: [Make.table("t1999"), Make.table("t20")])] + blocks)
        var scope = CompletionScope(outline: outline, schema: CompletionFixture.schema)
        #expect(Self.columns(scope.visibleSources(of: 0)) == [[], ["id", "name", "city", "referrer_id"]])
    }

    @Test func manySourcesStayLinear() async {
        let growth = await measureGrowth(size: 100, make: { count -> SQLOutline in
            let sources = (0..<count).map { Make.table($0 % 2 == 0 ? "customers" : "unloaded", alias: "t\($0)", at: $0..<($0 + 1)) }
            return SQLOutline(blocks: [Make.block(from: sources)])
        }, run: { outline in
            var scope = CompletionScope(outline: outline, schema: CompletionFixture.schema)
            return scope.visibleSources(of: 0).count
        })
        #expect(growth.isLinear, "\(growth)")
    }
}

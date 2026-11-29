import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// Statements and schemas made to mislead completion, and what it costs on large ones.
@Suite("Completion, adversarial")
struct CompletionAdversarialTests {
    private static func complete(_ text: String, schema: SchemaSnapshot = CompletionFixture.schema) -> CompletionResult {
        CompletionCandidatesTests.complete(text, schema: schema)
    }

    private static func columns(_ text: String, schema: SchemaSnapshot = CompletionFixture.schema) -> [String] {
        CompletionCandidatesTests.columns(text, schema: schema)
    }

    // MARK: Scope

    @Test func aRecursiveTableReferringToItselfThroughAStar() {
        let text = "WITH RECURSIVE tree AS (SELECT id, referrer_id FROM customers UNION ALL SELECT t.* FROM tree t JOIN customers c ON c.referrer_id = t.id WHERE t.|) SELECT * FROM tree"
        #expect(Self.columns(text) == ["id", "referrer_id"])
        #expect(Self.columns("WITH RECURSIVE tree AS (SELECT * FROM tree) SELECT | FROM tree").isEmpty)
        #expect(Self.columns("WITH RECURSIVE tree AS (SELECT * FROM customers UNION ALL SELECT * FROM tree) SELECT | FROM tree")
            == ["id", "name", "city", "referrer_id"])
        #expect(Self.columns("WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE |) SELECT i FROM n") == ["i"])
    }

    @Test func aCommonTableHidesATable() {
        #expect(Self.columns("WITH orders AS (SELECT city FROM customers) SELECT | FROM orders") == ["city"])
        #expect(Self.columns("WITH orders AS (SELECT city FROM orders WHERE |) SELECT 1").count == 6, "its own body reads the table")
        #expect(Self.columns("WITH orders AS (SELECT city FROM customers) SELECT | FROM shop.orders").count == 6)
        #expect(Self.complete("WITH unloaded AS (SELECT 1 AS x) SELECT | FROM unloaded").missingColumns.isEmpty)
    }

    @Test func aliasesHideTablesAndDatabases() {
        #expect(Self.columns("SELECT customers.| FROM orders customers").contains("total"))
        #expect(!Self.columns("SELECT customers.| FROM orders customers").contains("name"))
        let database = Self.complete("SELECT crm.| FROM orders crm").items
        #expect(database.first?.label == "id")
        #expect(!database.contains { $0.label == "leads" })
        #expect(Self.columns("SELECT c.| FROM orders c, customers d WHERE EXISTS (SELECT 1 FROM customers c)").contains("total"))
    }

    @Test func siblingSubqueriesKeepTheirOwnAliases() {
        let text = "SELECT (SELECT COUNT(*) FROM orders x WHERE x.id = 1), (SELECT MAX(x.|) FROM order_items x) FROM customers c"
        #expect(Self.columns(text) == ["order_id", "line_no", "product_id", "quantity"])
        #expect(Self.columns("SELECT * FROM orders WHERE id IN (SELECT x.order_id FROM order_items x) AND x.|").isEmpty)
    }

    @Test func correlatedSubqueriesInTheSelectListSeeTheirSurroundings() {
        let text = "SELECT c.name, (SELECT COUNT(*) FROM orders o WHERE o.customer_id = c.|) FROM customers c"
        #expect(Self.columns(text).first == "id")
        let own = Self.columns("SELECT (SELECT COUNT(*) FROM orders o WHERE |) FROM customers c")
        #expect(own.first == "id")
        #expect(own.contains("name") && own.contains("c.id"))
        let inner = own.firstIndex(of: "total") ?? Int.max
        let outer = own.firstIndex(of: "name") ?? -1
        #expect(inner < outer, "the inner table's columns first")
    }

    @Test func derivedTablesDoNotSeeTheirSurroundingsAndLateralOnesDo() {
        let derived = Self.columns("SELECT * FROM customers c JOIN (SELECT | FROM orders o) d ON 1")
        #expect(derived == ["id", "customer_id", "city", "status", "total", "total_with_tax"])
        #expect(Self.columns("SELECT * FROM customers c JOIN (SELECT * FROM orders o WHERE c.|) d ON 1").isEmpty)
        let lateral = Self.columns("SELECT * FROM customers c JOIN LATERAL (SELECT * FROM orders o WHERE |) d ON 1 JOIN order_items i ON 1")
        #expect(lateral.contains("name") && lateral.contains("c.id"))
        #expect(!lateral.contains("quantity"), "not the tables after it")
        #expect(Self.columns("SELECT * FROM customers c JOIN LATERAL (SELECT * FROM orders o WHERE c.|) d ON 1") == ["id", "name", "city", "referrer_id"])
    }

    @Test func theOrderOfAUnionUsesTheNamesOfItsFirstQuery() {
        let result = Self.complete("SELECT id, city AS town FROM orders UNION ALL SELECT id, name FROM customers ORDER BY |")
        #expect(result.items.filter { $0.kind == .column }.map(\.insertText) == ["id", "town"])
        #expect(!result.items.contains { $0.label == "name" || $0.label == "city" })
        #expect(result.autoOpen == .softly)
        #expect(Self.columns("SELECT * FROM customers UNION SELECT 1, 2, 3, 4 ORDER BY |") == ["id", "name", "city", "referrer_id"])
        #expect(Self.columns("(SELECT id FROM orders) UNION (SELECT id FROM customers ORDER BY |)").contains("name"), "a branch's own order")
    }

    @Test func afterAUnionInParenthesesTheOuterQueryGoesOn() {
        #expect(Self.columns("SELECT a FROM (SELECT city AS a FROM orders UNION SELECT name FROM customers) u WHERE |") == ["a"])
        #expect(Self.columns("WITH r AS (SELECT id FROM customers UNION ALL SELECT id FROM orders) SELECT * FROM r WHERE |") == ["id"])
        #expect(Self.columns("SELECT * FROM orders WHERE id IN (SELECT id FROM customers UNION SELECT 1) AND |").contains("total"))
    }

    @Test func aShadowedQualifierIsNotUsedForAnOuterColumn() {
        let columns = Self.columns("SELECT * FROM orders x WHERE EXISTS (SELECT 1 FROM customers x WHERE |)")
        #expect(columns.prefix(4) == ["id", "name", "city", "referrer_id"])
        #expect(!columns.contains("x.id") && !columns.contains("x.city"), "x.id is the inner one")
        #expect(columns.contains("total"))
    }

    @Test func namesAreCaseInsensitive() {
        #expect(Self.columns("SELECT O.| FROM ORDERS o").count == 6)
        #expect(Self.columns("SELECT ORDERS.| FROM orders").count == 6)
        #expect(Self.columns("SELECT Shop.Orders.cit| FROM orders") == ["city"])
        #expect(Self.columns("WITH Recent AS (SELECT City FROM Orders) SELECT RECENT.| FROM recent") == ["City"])
        #expect(CompletionCandidatesTests.snippets("SELECT * FROM ORDERS O JOIN CUSTOMERS C ON |") == ["C.id = O.customer_id"])
        #expect(Self.columns("SELECT | FROM orders JOIN customers USING (ID)").filter { $0 == "id" || $0.hasSuffix(".id") } == ["id"])
    }

    @Test func unfinishedStatementsKeepTheirScope() {
        #expect(Self.columns("SELECT | FROM orders o JOIN").contains("total"))
        #expect(Self.columns("SELECT o.| FROM orders o WHERE (").contains("total"))
        #expect(Self.columns("SELECT * FROM orders o WHERE o.id IN (SELECT oi.| FROM order_items oi").contains("quantity"))
        #expect(Self.columns("SELECT o.|\nFROM orders o\nGROUP").contains("total"))
        #expect(Self.columns("SELECT d.| FROM (SELECT * FROM orders) d").count == 6)
        #expect(Self.columns("SELECT d.| FROM (SELECT id, city FROM orders UNION SELECT 1, 2) d") == ["id", "city"])
    }

    // MARK: Schemas

    @Test func unknownTablesAndDatabasesAreNotAskedForAgainAndAgain() {
        for text in ["SELECT | FROM nosuch", "SELECT | FROM nosuch.t", "SELECT | FROM shop.nosuch", "SELECT x.| FROM orders o", "SELECT nosuch.t.| FROM orders",
                     "SELECT | FROM settle"] {
            let result = Self.complete(text)
            #expect(result.missingColumns.isEmpty, "\(text)")
            #expect(result.missingDatabases.isEmpty, "\(text)")
        }
        #expect(Self.complete("SELECT | FROM archive.old").missingDatabases == ["archive"])
        #expect(Self.complete("SELECT | FROM archive.old").missingColumns == [TableKey(database: "archive", table: "old")])
    }

    @Test func missingColumnsBehindStarsAreReported() {
        let unloaded = [TableKey(database: "shop", table: "unloaded")]
        #expect(Self.complete("SELECT d.| FROM (SELECT * FROM unloaded) d").missingColumns == unloaded)
        #expect(Self.complete("WITH a AS (SELECT * FROM unloaded), b AS (SELECT a.* FROM a) SELECT | FROM b").missingColumns == unloaded)
        #expect(Self.complete("SELECT d.| FROM (SELECT id FROM unloaded) d").missingColumns.isEmpty)
        #expect(Self.complete("SELECT o.| FROM orders o JOIN unloaded u ON 1").missingColumns.isEmpty, "a member needs only its own table")
        #expect(Self.complete("SELECT * FROM unloaded JOIN |").missingColumns == unloaded, "no relationships: names decide")
        #expect(Self.complete("UPDATE unloaded SET |").missingColumns == unloaded)
        #expect(Self.complete("INSERT INTO unloaded (|").missingColumns == unloaded)
    }

    @Test func emptySchemasOfferWhatTheGrammarAllows() {
        for text in ["SELECT * FROM |", "SELECT | FROM t", "SELECT t.| FROM t", "SELECT * FROM a JOIN |", "SELECT * FROM a JOIN b ON |", "INSERT INTO t (|",
                     "UPDATE t SET |", "CALL |", "USE |", "SELECT * FROM a JOIN b USING (|", "SELECT a FROM t GROUP BY |", "|", "DROP VIEW |"] {
            let result = CompletionCandidatesTests.complete(text, schema: SchemaSnapshot(), invocation: 2)
            #expect(result.missingColumns.isEmpty && result.missingDatabases.isEmpty, "\(text)")
            #expect(!result.items.contains { $0.kind == .table || $0.kind == .column && $0.detail != nil }, "\(text)")
        }
        #expect(Self.complete("SELECT | FROM t", schema: SchemaSnapshot()).items.contains { $0.label == "CASE" })
        #expect(Self.complete("SELECT x.y.|", schema: SchemaSnapshot()).missingColumns == [TableKey(database: "x", table: "y")],
                "before the databases are known, a qualified table may exist")
        let notLoaded = SchemaSnapshot(currentDatabase: "shop", databases: ["shop"])
        #expect(Self.complete("SELECT * FROM |", schema: notLoaded).missingDatabases == ["shop"])
        #expect(Self.complete("SELECT | FROM t", schema: notLoaded).missingDatabases == ["shop"])
    }

    // MARK: Cursors

    @Test func theCursorMayBeAnywhere() {
        let text = "SELECT o.city, 'a;b' FROM `orders` o -- x\nWHERE o.id = 1.5e3; /* c */ select * from customers"
        let length = (text as NSString).length
        for cursor in -3...(length + 3) {
            let result = CompletionEngine.complete(text: text, cursor: cursor, schema: CompletionFixture.schema)
            let clamped = max(0, min(cursor, length))
            #expect(result.replacementRange.lowerBound >= 0 && result.replacementRange.upperBound <= length, "\(cursor)")
            #expect(result.replacementRange.lowerBound <= clamped && clamped <= result.replacementRange.upperBound, "\(cursor)")
            _ = result.narrowed(in: text as NSString, cursor: clamped)
        }
        #expect(CompletionEngine.complete(text: "", cursor: 0, schema: CompletionFixture.schema).items.contains { $0.label == "SELECT" })
        #expect(CompletionEngine.complete(text: "", cursor: 99, schema: CompletionFixture.schema).replacementRange == 0..<0)
        #expect(CompletionEngine.complete(text: "SELECT * FROM or", cursor: Int.max, schema: CompletionFixture.schema).items.first?.label == "orders")
        #expect(CompletionEngine.complete(text: "SELECT 1", cursor: Int.min, schema: CompletionFixture.schema).replacementRange.lowerBound == 0)
    }

    /// Every prefix of statements of all kinds, whole and with a token missing, with every option.
    @Test func everyPrefixOfACorpusIsHandled() async {
        let corpus = [
            "WITH RECURSIVE r (a) AS (SELECT 1 UNION ALL SELECT a + 1 FROM r), s AS (SELECT * FROM r) SELECT s.*, o.`city` FROM s JOIN orders AS o USING (id) WHERE o.status IN ('new', 'paid') GROUP BY o.city, 2 HAVING COUNT(*) > 1 ORDER BY s.a DESC LIMIT 5",
            "INSERT INTO shop.orders (id, city) VALUES (1, 'x'), (2, UPPER('y')) ON DUPLICATE KEY UPDATE city = VALUES(city)",
            "UPDATE orders o LEFT JOIN customers c ON c.id = o.customer_id SET o.city = c.city, o.total = 1 WHERE c.name LIKE 'a%'",
            "DELETE o FROM orders o NATURAL JOIN customers WHERE EXISTS (SELECT 1 FROM crm.contacts t WHERE t.customer_id = o.customer_id)",
            "SELECT * FROM (SELECT d.* FROM (SELECT * FROM orders) d) e, LATERAL (SELECT e.city) f, JSON_TABLE('[]', '$' COLUMNS (x INT PATH '$')) j",
            "ALTER TABLE customers ADD COLUMN x INT AFTER city, DROP INDEX i, ADD KEY k (name, city)",
            "CREATE TABLE t (a INT, b INT, KEY (a), CHECK (a > b)) ENGINE = InnoDB",
        ]
        let schema = CompletionFixture.schema
        let failures: [String] = await onDedicatedThread {
            var failures: [String] = []
            for text in corpus {
                let units = text as NSString
                for cursor in 0...units.length {
                    for body in [units.substring(to: cursor), text] {
                        for invocation in 0...2 {
                            var options = CompletionOptions(qualification: CompletionOptions.Qualification.allCases[invocation], addsTableAliases: invocation == 1)
                            options.usage = CompletionUsage(counts: ["city": 3])
                            let request = CompletionRequest(text: body, cursor: cursor, invocation: invocation)
                            let result = CompletionEngine.complete(request, schema: schema, options: options)
                            for item in result.items {
                                let length = item.insertText.utf16.count
                                let isSound = !item.insertText.isEmpty && (item.caretOffset.map { $0 >= 0 && $0 <= length } ?? true)
                                    && item.matchedRanges.allSatisfy { $0.upperBound <= item.label.utf16.count } && !(item.trailingSpace && item.caretOffset != nil)
                                if !isSound { failures.append("\(body.prefix(40))… at \(cursor): \(item)") }
                            }
                        }
                    }
                }
            }
            return failures
        }
        #expect(failures.isEmpty, "\(failures.prefix(3))")
    }

    // MARK: Size

    @Test func aThousandSourcesStayLinear() async {
        let growth = await measureGrowth(size: 30, repeats: 12, make: { count -> String in
            let sources = (0..<count).map { "\($0 % 2 == 0 ? "orders" : "customers") t\($0)" }.joined(separator: ", ")
            return "SELECT  FROM \(sources)"
        }, run: { text in
            CompletionEngine.complete(text: text, cursor: 7, schema: CompletionFixture.schema).items.count
        })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func aThousandSourcesAreAllOffered() {
        let sources = (0..<1_000).map { "\($0 % 2 == 0 ? "orders" : "customers") t\($0)" }.joined(separator: ", ")
        let columns = Self.columns("SELECT t999.| FROM \(sources)")
        #expect(columns == ["id", "name", "city", "referrer_id"])
        let typed = CompletionCandidatesTests.complete("SELECT refer| FROM \(sources)")
        #expect(typed.items.count == 500)
        #expect(typed.items.last?.insertText == "t999.referrer_id")
    }

    @Test func joinsOfManySourcesStayLinear() async {
        let growth = await measureGrowth(size: 20, repeats: 12, make: { count -> String in
            let joins = (1..<count).map { "JOIN customers t\($0) ON t\($0).id = t0.customer_id" }.joined(separator: " ")
            return "SELECT * FROM orders t0 \(joins) JOIN "
        }, run: { text in
            CompletionEngine.complete(text: text, cursor: (text as NSString).length, schema: CompletionFixture.schema).items.count
        })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func openingAListOfTablesStaysLinear() async {
        let growth = await measureGrowth(size: 500, repeats: 12, make: { count -> SchemaSnapshot in
            let objects = (0..<count).map { SchemaSnapshot.ObjectEntry(name: "tbl_\($0 % 97)_report_\($0)", kind: .table) }
            return SchemaSnapshot(currentDatabase: "big", databases: ["big"], objectsByDatabase: ["big": objects])
        }, run: { CompletionEngine.complete(text: "SELECT * FROM t", cursor: 15, schema: $0).items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func wideTablesStayLinear() async {
        let growth = await measureGrowth(size: 40, repeats: 12, make: { count -> SchemaSnapshot in
            let columns = (0..<count).map { CompletionFixture.column("col_\($0)") }
            return SchemaSnapshot(currentDatabase: "s", databases: ["s"], objectsByDatabase: ["s": [.init(name: "a", kind: .table), .init(name: "b", kind: .table)]],
                                  columnsByTable: [TableKey(database: "s", table: "a"): columns, TableKey(database: "s", table: "b"): columns])
        }, run: { CompletionEngine.complete(text: "SELECT  FROM a JOIN b ON a.col_1 = b.col_1", cursor: 7, schema: $0).items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func chainsOfCommonTablesStayLinear() async {
        let columns = (0..<200).map { CompletionFixture.column("col_\($0)") }
        let schema = SchemaSnapshot(currentDatabase: "s", databases: ["s"], objectsByDatabase: ["s": [.init(name: "a", kind: .table)]],
                                    columnsByTable: [TableKey(database: "s", table: "a"): columns])
        let growth = await measureGrowth(size: 3, repeats: 12, make: { count -> String in
            let tables = (1...count).map { "t\($0) AS (SELECT * FROM t\($0 - 1))" }.joined(separator: ", ")
            return "WITH t0 AS (SELECT * FROM a), \(tables) SELECT  FROM t\(count)"
        }, run: { text in
            let cursor = (text as NSString).range(of: "SELECT  FROM").location + 7
            return CompletionEngine.complete(text: text, cursor: cursor, schema: schema).items.count
        })
        #expect(growth.isLinear, "\(growth)")
    }
}

import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// What completion offers where, resolved against the schema and the statement (design D2).
@Suite("Completion candidates")
struct CompletionCandidatesTests {
    /// `|` marks the cursor.
    static func complete(_ textWithCursor: String, schema: SchemaSnapshot = CompletionFixture.schema, options: CompletionOptions = CompletionOptions(),
                         invocation: Int = 0, limit: Int = 2_000) -> CompletionResult {
        let cursor = (textWithCursor as NSString).range(of: "|").location
        let text = textWithCursor.replacingOccurrences(of: "|", with: "")
        return CompletionEngine.complete(CompletionRequest(text: text, cursor: cursor, invocation: invocation), schema: schema, options: options, limit: limit)
    }

    static func labels(_ text: String, schema: SchemaSnapshot = CompletionFixture.schema, invocation: Int = 0) -> [String] {
        complete(text, schema: schema, invocation: invocation).items.map(\.label)
    }

    static func items(_ text: String, _ kind: CompletionItem.Kind, schema: SchemaSnapshot = CompletionFixture.schema,
                      options: CompletionOptions = CompletionOptions()) -> [CompletionItem] {
        complete(text, schema: schema, options: options).items.filter { $0.kind == kind }
    }

    /// What goes in for the columns, in order.
    static func columns(_ text: String, schema: SchemaSnapshot = CompletionFixture.schema, options: CompletionOptions = CompletionOptions()) -> [String] {
        items(text, .column, schema: schema, options: options).map(\.insertText)
    }

    static func snippets(_ text: String, schema: SchemaSnapshot = CompletionFixture.schema, options: CompletionOptions = CompletionOptions()) -> [String] {
        items(text, .snippet, schema: schema, options: options).map(\.insertText)
    }

    static func item(_ text: String, _ label: String, schema: SchemaSnapshot = CompletionFixture.schema, options: CompletionOptions = CompletionOptions(),
                     invocation: Int = 0) -> CompletionItem? {
        complete(text, schema: schema, options: options, invocation: invocation).items.first { $0.label == label }
    }

    // MARK: Spec scenarios

    @Test func selectComesFirstInASubqueryOfIn() {
        #expect(Self.labels("SELECT * FROM orders WHERE id IN (sel|").first == "SELECT")
        #expect(Self.labels("SELECT * FROM (|").first == "SELECT")
        #expect(Self.complete("SELECT * FROM (|").autoOpen == .whenTyping, "Return after the parenthesis is a line break")
        #expect(Self.labels("SELECT * FROM (ord|").first == "orders", "a table may stand there too")
        #expect(Self.labels("SELECT * FROM orders WHERE (|").first == "id", "a condition is likelier")
    }

    @Test func unionBranchesSeeTheirOwnTables() {
        let columns = Self.columns("SELECT city FROM orders UNION SELECT | FROM customers")
        #expect(columns == ["id", "name", "city", "referrer_id"])
    }

    @Test func afterACompleteOperandOnlyOperatorsFollow() {
        let result = Self.complete("SELECT * FROM orders o WHERE o.total > 5 an|")
        #expect(result.items.first?.label == "AND")
        #expect(!result.items.contains { $0.kind == .column })
    }

    @Test func anAmbiguousColumnGoesInWithItsAlias() {
        let city = Self.items("SELECT cit| FROM orders o JOIN customers c ON c.id = o.customer_id", .column)
        #expect(city.map(\.label) == ["city", "city"])
        #expect(city.map(\.insertText) == ["o.city", "c.city"])
        #expect(city.map(\.detail) == ["varchar(32) · o", "varchar(32) · c"])
    }

    @Test func theJoinConditionComesFirstAfterOn() {
        let result = Self.complete("SELECT * FROM orders o JOIN customers c ON |")
        #expect(result.items.first?.insertText == "c.id = o.customer_id")
        #expect(result.items.first?.kind == .snippet)
        #expect(result.autoOpen == .softly)
    }

    @Test func keywordsFollowTheStatementsLetterCase() {
        #expect(Self.item("select * from orders whe|", "where")?.insertText == "where")
        #expect(Self.item("SELECT * FROM orders whe|", "WHERE")?.insertText == "WHERE")
        #expect(Self.item("select * FROM orders whe|", "WHERE")?.insertText == "WHERE", "the last keyword before the cursor")
        #expect(Self.item("select `FROM` from orders o whe|", "where") != nil, "quoted names are not keywords")
        #expect(Self.item("SELECT status, date FROM orders whe|", "WHERE") != nil, "column names say nothing")
        #expect(Self.item("sel|", "select") != nil, "nothing to follow: as typed")
        #expect(Self.item("Sel|", "SELECT") != nil)
        #expect(Self.item("|", "SELECT") != nil)
        let opened = Self.complete("|")
        #expect(opened.narrowed(in: "sel", cursor: 3)?.items.first?.insertText == "select", "also when the list opened before the letters")
        #expect(Self.item("select * from orders whe|", "WHERE", options: CompletionOptions(keywordCase: .upper)) != nil)
        #expect(Self.item("SELECT * FROM orders WHE|", "where", options: CompletionOptions(keywordCase: .lower)) != nil)
    }

    @Test func functionsFollowTheStatementsCalls() {
        #expect(Self.item("SELECT count(*), su| FROM orders", "sum")?.insertText == "sum()")
        #expect(Self.item("select SUM(total), cou| from orders", "COUNT") != nil)
        #expect(Self.item("select cou| from orders", "count") != nil, "else as the keywords")
        #expect(Self.item("SELECT cou| FROM orders", "COUNT") != nil)
        #expect(Self.item("SELECT cou|, sum(total) FROM orders", "count") != nil, "calls after the cursor count too")
    }

    // MARK: Typed in full

    /// Columns that start with, or are, words of the grammar.
    static let wordy: SchemaSnapshot = {
        let names = ["nullable", "true_up", "default_city", "current_date_utc", "order_no", "or_else", "interval", "date", "case_no", "x"]
        let columns = names.map { CompletionFixture.column($0) }
        let outside = ["case", "count", "distinct_id", "quantity"].map { CompletionFixture.column($0) }
        return SchemaSnapshot(currentDatabase: "shop", databases: ["shop", "ads"],
                              objectsByDatabase: ["shop": CompletionFixture.objects(.table, "t", "other"),
                                                  "ads": CompletionFixture.objects(.table, "t_log", "x", "status")],
                              columnsByTable: [TableKey(database: "shop", table: "t"): columns, TableKey(database: "shop", table: "other"): outside])
    }()

    static let typedInFull = [
        ("UPDATE t SET x = null|", "NULL"), ("UPDATE t SET x = default|", "DEFAULT"), ("UPDATE t SET x = current_date|", "CURRENT_DATE"),
        ("SELECT * FROM t WHERE x = true|", "TRUE"), ("SELECT * FROM t WHERE x IN (1, null|)", "NULL"),
        ("SELECT case| FROM t", "CASE"), ("SELECT * FROM t WHERE x IN (SELECT x FROM t) or|", "OR"),
        ("SELECT * FROM t ORDER BY x desc|", "DESC"), ("INSERT INTO t (x) VALUES (default|)", "DEFAULT"),
        ("INSERT INTO t (x) VALUES (null|)", "NULL"), ("select * from t where x = null|", "NULL"),
    ]

    @Test func aWordOfTheGrammarTypedInFullComesFirst() {
        for (text, expected) in Self.typedInFull {
            let first = Self.complete(text, schema: Self.wordy).items.first
            #expect(first?.label.uppercased() == expected && first?.kind == .keyword, "\(text): \(String(describing: first?.label))")
        }
        #expect(Self.labels("UPDATE t SET x = nul|", schema: Self.wordy).first == "nullable", "until it is typed in full")
        #expect(Self.labels("UPDATE t SET x = null|", schema: Self.wordy).prefix(2) == ["null", "nullable"], "the longer name comes next")
        #expect(Self.labels("UPDATE t SET x = nulla|", schema: Self.wordy) == ["nullable"])
    }

    /// Upper-case statements with lower-case words, the reverse, and letters of both.
    static let keywordsTypedInFull = [
        ("UPDATE t SET x = null|", "null"), ("SELECT * FROM t WHERE x = true|", "true"), ("SELECT * FROM t ORDER BY x desc|", "desc"),
        ("SELECT * FROM t WHERE x IN (select|", "select"), ("update t set x = NULL|", "NULL"), ("select * from t where x = TRUE|", "TRUE"),
        ("select * from t order by x DESC|", "DESC"), ("select * from t where x in (SELECT|", "SELECT"), ("UPDATE t SET x = Null|", "Null"),
        ("select * from t where x in (Select|", "Select"), ("select|", "select"), ("SELECT|", "SELECT"), ("SeLeCt|", "SeLeCt"),
    ]

    @Test func aKeywordTypedInFullKeepsItsLettersUnderFollowStatement() {
        for (text, typed) in Self.keywordsTypedInFull {
            let item = Self.complete(text, schema: Self.wordy).items.first
            #expect(item?.kind == .keyword && item?.label == typed && item?.insertText == typed, "\(text): \(String(describing: item?.insertText))")
        }
        #expect(Self.complete("SELECT * FROM t WHERE x IN (select|", schema: Self.wordy).items.first?.trailingSpace == true)
        #expect(Self.complete("UPDATE t SET x = null|", schema: Self.wordy).items.first?.matchedRanges == [0..<4])
    }

    @Test func aChosenLetterCaseAppliesToKeywordsTypedInFull() {
        for (text, typed) in Self.keywordsTypedInFull {
            let upper = Self.complete(text, schema: Self.wordy, options: CompletionOptions(keywordCase: .upper)).items.first
            #expect(upper?.label == typed.uppercased() && upper?.insertText == typed.uppercased(), "\(text)")
            let lower = Self.complete(text, schema: Self.wordy, options: CompletionOptions(keywordCase: .lower)).items.first
            #expect(lower?.label == typed.lowercased() && lower?.insertText == typed.lowercased(), "\(text)")
        }
    }

    @Test func aKeywordTypedInPartAndAFunctionFollowTheStatement() {
        #expect(Self.item("UPDATE t SET x = nul|", "NULL", schema: Self.wordy)?.insertText == "NULL")
        #expect(Self.item("update t set x = NUL|", "null", schema: Self.wordy)?.insertText == "null")
        #expect(Self.item("SELECT * FROM t order|", "ORDER BY", schema: Self.wordy)?.insertText == "ORDER BY", "a word of a phrase is not all of it")
        #expect(Self.item("SELECT count| FROM t", "COUNT", schema: Self.wordy)?.insertText == "COUNT()")
        #expect(Self.item("select COUNT| from t", "count", schema: Self.wordy)?.insertText == "count()")
        #expect(Self.item("CREATE TABLE a (b int|", "int")?.insertText == "int", "a type typed in full as well")
        let kelvin = Self.complete("SELECT * FROM t WHERE x LI\u{212A}E|", schema: Self.wordy).items.first { $0.kind == .keyword }
        #expect(kelvin?.insertText == "LIKE", "a letter that only lower-cases to one of the keyword's")
        #expect(Self.item("UPDATE t SET x = nu|ll", "NULL", schema: Self.wordy)?.insertText == "NULL", "only what stands before the cursor is typed")
    }

    @Test func narrowingFollowsTheLettersTyped() throws {
        let start = "UPDATE t SET x = "
        let opened = Self.complete(start + "|", schema: Self.wordy)
        func keyword(_ typed: String) throws -> String? {
            let text = (start + typed) as NSString
            return try #require(opened.narrowed(in: text, cursor: text.length)).items.first { $0.kind == .keyword }?.insertText
        }
        for (typed, expected) in [("nul", "NULL"), ("null", "null"), ("nul", "NULL"), ("NULL", "NULL"), ("Null", "Null")] {
            #expect(try keyword(typed) == expected, "\(typed)")
        }
    }

    @Test func aColumnBeatsTheKeywordOrFunctionOfItsName() {
        let interval = Self.complete("SELECT * FROM t WHERE interval|", schema: Self.wordy).items
        #expect(interval.prefix(2).map(\.kind) == [.column, .keyword])
        #expect(interval.first?.insertText == "`interval`")
        let date = Self.complete("SELECT date| FROM t", schema: Self.wordy).items
        #expect(date.prefix(2).map(\.kind) == [.column, .function])
    }

    @Test func narrowingKeepsWhatIsTypedInFullFirst() throws {
        let start = "UPDATE t SET x = "
        let opened = Self.complete(start + "|", schema: Self.wordy)
        func first(_ typed: String) throws -> String? {
            let text = (start + typed) as NSString
            return try #require(opened.narrowed(in: text, cursor: text.length)).items.first?.label
        }
        // Letter by letter, one too many, then Backspace.
        for (typed, expected) in [("n", "nullable"), ("nu", "nullable"), ("nul", "nullable"), ("null", "null"), ("nulla", "nullable"), ("null", "null"), ("nul", "nullable")] {
            #expect(try first(typed) == expected, "\(typed)")
        }
        #expect(try first("DATE") == "date", "the column, as before")
    }

    @Test func aTableTypedInFullIsNotReplacedByItsJoin() {
        let items = Self.complete("SELECT * FROM orders o JOIN customers|").items
        #expect(items.first?.kind == .table)
        #expect(items.first?.insertText == "customers")
        #expect(items.dropFirst().first?.kind == .snippet)
        #expect(Self.complete("SELECT * FROM orders o JOIN customer|").items.first?.kind == .snippet)
    }

    @Test func aWordTypedInFullIsNotReplacedByTheValueOfThatName() {
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop"], objectsByDatabase: ["shop": CompletionFixture.objects(.table, "t")],
                                    columnsByTable: [TableKey(database: "shop", table: "t"): [CompletionFixture.column("flag", "enum('true','paid')")]])
        #expect(Self.labels("SELECT * FROM t WHERE flag = true|", schema: schema).first == "true")
        #expect(Self.labels("SELECT * FROM t WHERE flag = tru|", schema: schema).first == "'true'")
        #expect(Self.labels("SELECT * FROM t WHERE flag = paid|", schema: schema).first == "'paid'", "nothing else is meant")
    }

    @Test func columnsOfTablesNotInTheStatementDoNotReplaceWords() {
        #expect(Self.labels("SELECT case|", schema: Self.wordy).first == "case")
        #expect(Self.labels("SELECT count|", schema: Self.wordy).prefix(2) == ["COUNT", "count"], "the column is still listed")
        #expect(Self.labels("SELECT distinct|", schema: Self.wordy).first == "distinct")
        #expect(Self.labels("SELECT quantity|", schema: Self.wordy).first == "quantity")
    }

    /// Usage sorts before length, so a longer name used often must not pass one typed in full.
    @Test func usageDoesNotLiftALongerNameOverOneTypedInFull() {
        let options = CompletionOptions(usage: CompletionUsage(counts: ["note_text": 500, "nullable": 500, "t_log": 500]))
        let columns = ["note", "note_text", "nullable"].map { CompletionFixture.column($0) }
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop"], objectsByDatabase: ["shop": CompletionFixture.objects(.table, "t", "t_log")],
                                    columnsByTable: [TableKey(database: "shop", table: "t"): columns])
        func labels(_ text: String) -> [String] { Self.complete(text, schema: schema, options: options).items.map(\.label) }
        #expect(labels("SELECT note|").prefix(2) == ["note", "note_text"], "also before there is a FROM")
        #expect(labels("SELECT no|").first == "note_text", "until it is typed in full")
        #expect(labels("SELECT note| FROM t").prefix(2) == ["note", "note_text"])
        #expect(labels("UPDATE t SET note = null|").prefix(2) == ["null", "nullable"])
        #expect(labels("SELECT * FROM t|").prefix(2) == ["t", "t_log"])
    }

    @Test func whatDoesNotFitNeverComesFirst() {
        // Names of other databases match behind those that need no qualifier, also when typed in full.
        #expect(Self.labels("SELECT * FROM t|", schema: Self.wordy, invocation: 2).first == "t")
        let order = Self.complete("SELECT * FROM t WHERE order|", schema: Self.wordy, invocation: 2).items
        #expect(order.first?.label == "order_no", "ORDER is no operand, however much was asked for")
        #expect(order.contains { $0.label == "order" && $0.kind == .keyword })
        #expect(Self.labels("SELECT * FROM t WHERE or|", schema: Self.wordy, invocation: 2).first == "or_else")
        #expect(Self.labels("SELECT * FROM t WHERE or|", schema: Self.wordy).contains("OR") == false)
        let status = Self.complete("SELECT * FROM orders WHERE sum|", invocation: 2).items
        #expect(status.first?.label == "SUM", "nothing that fits: it is what was asked for")
        let table = Self.complete("SELECT * FROM orders WHERE order_items|", invocation: 2).items
        #expect(table.first?.kind == .table, "a table to qualify with, when nothing else matches")
    }

    // MARK: Contract of an item

    @Test func functionsGoInWithTheirParentheses() {
        let count = Self.item("SELECT cou| FROM orders", "COUNT")
        #expect(count?.insertText == "COUNT()")
        #expect(count?.caretOffset == 6)
        #expect(count?.detail == "COUNT(expr)")
        #expect(count?.documentation == "Number of non-NULL values")
        for name in ["NOW", "CURDATE", "UUID", "DATABASE", "ROW_NUMBER"] {
            let item = Self.item("SELECT \(name.prefix(3).lowercased())| FROM orders", name)
            #expect(item?.insertText == name + "()", "\(name)")
            #expect(item?.caretOffset == nil, "\(name): after the parentheses")
        }
        let call = Self.item("SELECT cou|(id) FROM orders", "COUNT")
        #expect(call?.insertText == "COUNT", "its parentheses follow")
        #expect(call?.caretOffset == nil)
        #expect(Self.item("SELECT cou| (id) FROM orders", "COUNT")?.insertText == "COUNT")
        #expect(Self.item("SELECT cou|\n(SELECT 1)", "COUNT")?.insertText == "COUNT()", "on another line")
    }

    @Test func onlyArgumentsOutsideBracketsCount() {
        func takes(_ signature: String) -> Bool {
            FunctionItems.takesArguments(SQLFunction(name: "F", signature: signature, summary: "", category: .math))
        }
        #expect(!takes("F()"))
        #expect(!takes("F([a])"))
        #expect(takes("F([b,] x)"))
        #expect(takes("F(a[, b])"))
        #expect(takes("F([BOTH x FROM] s)"))
        #expect(!takes("F() OVER (…)"))
        #expect(takes("F"))
        #expect(takes("F(["))
    }

    @Test func keywordsSayWhatFollowsThem() {
        let from = Self.item("SELECT * fr|", "FROM")
        #expect(from?.trailingSpace == true)
        #expect(from?.continues == true)
        let null = Self.item("SELECT * FROM orders WHERE city IS nul|", "NULL")
        #expect(null?.trailingSpace == false)
        #expect(null?.continues == false)
        let limit = Self.item("SELECT * FROM orders lim|", "LIMIT")
        #expect(limit?.trailingSpace == true)
        #expect(limit?.continues == false)
        for (text, label) in [("SELECT * FROM orders gro|", "GROUP BY"), ("SELECT * FROM orders lef|", "LEFT JOIN"), ("ins|", "insert into"),
                              ("UPDATE orders se|", "SET"), ("us|", "use"), ("cal|", "call"), ("SELECT * FROM orders o JOIN customers c o|", "ON")] {
            #expect(Self.item(text, label)?.continues == true, "\(text)")
        }
        let descending = Self.item("SELECT * FROM orders ORDER BY id des|", "DESC")
        #expect(descending?.trailingSpace == false)
    }

    @Test func databasesQualifyWhereATableFollows() {
        let database = Self.item("SELECT * FROM cr|", "crm")
        #expect(database?.insertText == "crm.")
        #expect(database?.continues == true)
        #expect(Self.item("USE cr|", "crm")?.insertText == "crm")
        #expect(Self.item("USE cr|", "crm")?.continues == false)
        #expect(Self.item("CALL cr|", "crm")?.insertText == "crm.")
        #expect(Self.item("SELECT * FROM `cr|`", "crm")?.insertText == "`crm`.")
        let newName = Self.complete("RENAME TABLE orders TO cr|")
        #expect(newName.items.map(\.insertText) == ["crm."])
    }

    @Test func columnsAndTablesAreDocumented() {
        #expect(Self.item("SELECT * FROM ord|", "orders")?.documentation == "Placed orders")
        #expect(Self.item("SELECT | FROM orders", "id")?.documentation == "Primary key · NOT NULL · AUTO_INCREMENT")
        #expect(Self.item("SELECT | FROM orders", "city")?.documentation == "Delivery city")
        #expect(Self.item("SELECT | FROM orders", "city")?.detail == "varchar(32) · orders")
        #expect(Self.item("SELECT | FROM orders o", "customer_id")?.documentation == "Indexed")
    }

    @Test func matchedLettersAreMarkedInTheList() {
        #expect(Self.item("SELECT custid| FROM orders", "customer_id")?.matchedRanges == [0..<4, 9..<11])
        #expect(Self.item("SELECT * FROM orders o JOIN cus|", "customers")?.matchedRanges == [0..<3])
        let join = Self.items("SELECT * FROM orders o JOIN cus|", .snippet).first
        #expect(join?.matchedRanges == [0..<3])
        let qualified = Self.item("SELECT * FROM lead|", "crm.leads")
        #expect(qualified?.matchedRanges == [4..<8])
        #expect(Self.item("select * from orders wh|", "where")?.matchedRanges == [0..<2])
    }

    @Test func itemsAreDistinct() {
        for text in ["SELECT | FROM orders o JOIN customers c ON c.id = o.customer_id", "SELECT * FROM |", "SELECT * FROM orders o JOIN |",
                     "SELECT * FROM orders o JOIN customers c ON |", "SELECT city, COUNT(*) FROM orders GROUP BY |"] {
            let ids = Self.complete(text, invocation: 2).items.map(\.id)
            #expect(Set(ids).count == ids.count, "\(text)")
        }
    }

    // MARK: Tables

    @Test func tablesThenDatabasesAndNoRoutines() {
        let result = Self.complete("SELECT * FROM |")
        #expect(result.items.map(\.label) == ["customers", "order_items", "orders", "unloaded", "v_paid", "archive", "crm", "shop"])
        #expect(result.autoOpen == .immediately)
        #expect(!Self.labels("SELECT * FROM t|").contains("tax_of"), "a stored function is no table")
    }

    @Test func storedFunctionsAreCalled() {
        let function = Self.item("SELECT tax| FROM orders", "tax_of")
        #expect(function?.kind == .routine)
        #expect(function?.insertText == "tax_of()")
        #expect(function?.caretOffset == 7)
        #expect(Self.item("SELECT tax|(1)", "tax_of")?.insertText == "tax_of")
        #expect(Self.item("SELECT shop.ta|", "tax_of")?.insertText == "tax_of()")
        #expect(Self.labels("CALL |").contains("settle"))
        #expect(!Self.labels("CALL |").contains("tax_of"))
    }

    @Test func tablesOfOtherDatabasesComeQualifiedOnceAFewLettersAreTyped() {
        #expect(!Self.labels("SELECT * FROM |").contains("crm.leads"))
        #expect(!Self.labels("SELECT * FROM le|").contains("crm.leads"))
        let leads = Self.item("SELECT * FROM lea|", "crm.leads")
        #expect(leads?.insertText == "crm.leads")
        #expect(leads?.kind == .table)
        let opened = Self.complete("SELECT * FROM |")
        #expect(opened.narrowed(in: "SELECT * FROM lea", cursor: 17)?.items.map(\.label).contains("crm.leads") == true, "also in an open list")
        #expect(Self.labels("SELECT * FROM |", invocation: 2).contains("crm.leads"), "asked for again: at once")
        #expect(Self.labels("SELECT * FROM con|").last == "crm.contacts")
        #expect(Self.item("SELECT * FROM `lea|`", "crm.leads")?.insertText == "`crm`.`leads`")
    }

    @Test func namesOfTheCurrentDatabaseComeBeforeQualifiedOnes() {
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop", "ads"],
                                    objectsByDatabase: ["shop": [.init(name: "daily_impressions", kind: .table)], "ads": [.init(name: "impressions", kind: .table)]])
        #expect(Self.labels("SELECT * FROM impressions|", schema: schema) == ["daily_impressions", "ads.impressions"])
    }

    @Test func commonTablesAreListedWhereTheyAreVisible() {
        let text = "WITH recent AS (SELECT id FROM orders), big AS (SELECT * FROM |) SELECT * FROM big"
        let tables = Self.items(text, .table)
        #expect(tables.first?.label == "recent")
        #expect(tables.first?.detail == "CTE")
        #expect(!tables.contains { $0.label == "big" })
        #expect(Self.labels("WITH recent AS (SELECT id FROM orders) SELECT * FROM |").first == "recent")
        #expect(!Self.labels("WITH recent AS (SELECT id FROM orders) INSERT INTO |").contains("recent"))
    }

    @Test func viewsOnlyWhereOnlyViewsFit() {
        let labels = Self.labels("DROP VIEW |")
        #expect(labels.contains("v_paid"))
        #expect(!labels.contains("orders"))
    }

    @Test func tablesThatHoldTheSelectedColumnsComeFirst() {
        #expect(Self.labels("SELECT quantity, product_id FROM |").first == "order_items")
        #expect(Self.labels("SELECT referrer_id, city FROM |").prefix(2) == ["customers", "orders"])
        #expect(Self.labels("SELECT * FROM |").first == "customers", "natural order otherwise")
    }

    @Test func aliasesAreAddedWhenAskedFor() {
        let options = CompletionOptions(addsTableAliases: true)
        #expect(Self.item("SELECT * FROM order_i|", "order_items", options: options)?.insertText == "order_items oi")
        #expect(Self.item("SELECT * FROM orders o JOIN o|", "orders", options: options)?.insertText == "orders o2")
        #expect(Self.item("SELECT * FROM lea|", "crm.leads", options: options)?.insertText == "crm.leads l")
        #expect(Self.item("SELECT * FROM order_i| oi", "order_items", options: options)?.insertText == "order_items", "it has one")
        #expect(Self.item("SELECT * FROM order_i| AS x", "order_items", options: options)?.insertText == "order_items")
        #expect(Self.item("SELECT * FROM order_i| WHERE 1", "order_items", options: options)?.insertText == "order_items oi")
        #expect(Self.item("UPDATE order_i|", "order_items", options: options)?.insertText == "order_items")
        #expect(Self.item("SELECT * FROM crm.lea|", "leads", options: options)?.insertText == "leads l")
        #expect(Self.item("SELECT * FROM `order_i|`", "order_items", options: options)?.insertText == "`order_items` oi")
        #expect(Self.item("SELECT * FROM order_i|", "order_items")?.insertText == "order_items")
    }

    @Test func anAliasIsOfferedAfterATable() {
        let result = Self.complete("SELECT * FROM order_items o|")
        #expect(result.items.contains { $0.kind == .keyword && $0.label == "ORDER BY" })
        let typed = Self.complete("SELECT * FROM orders o|")
        #expect(typed.items.first?.label == "o", "the alias being typed is not taken for ORDER BY")
        #expect(typed.items.first?.kind == .alias)
    }

    @Test func aliasesAreInitialsThatClashWithNothing() {
        #expect(TableAliases.alias(for: "order_items", taken: []) == "oi")
        #expect(TableAliases.alias(for: "order_items", taken: ["oi", "oi2"]) == "oi3")
        #expect(TableAliases.alias(for: "OrderItems", taken: []) == "oi")
        #expect(TableAliases.alias(for: "invoice_notes", taken: []) == "in2", "IN is reserved")
        #expect(TableAliases.alias(for: "2024_report", taken: []) == "r")
        #expect(TableAliases.alias(for: "吉隆坡", taken: []) == "t")
        #expect(TableAliases.alias(for: "", taken: ["t"]) == "t2")
    }

    @Test func tablesOfADatabaseAfterItsDot() {
        #expect(Self.labels("SELECT * FROM crm.|") == ["contacts", "leads"])
        #expect(Self.labels("SELECT crm.|") == ["contacts", "leads"])
        #expect(Self.complete("SELECT * FROM crm.|").autoOpen == .whenTyping)
        #expect(Self.complete("SELECT * FROM archive.|").missingDatabases == ["archive"])
        #expect(Self.complete("SELECT * FROM nosuch.|").missingDatabases.isEmpty)
        #expect(Self.labels("SELECT * FROM `crm`.`le|`") == ["leads"])
        #expect(Self.item("SELECT * FROM `crm`.`le|`", "leads")?.insertText == "`leads`")
    }

    // MARK: Joins

    @Test func joinsComeFromRelationships() {
        let snippets = Self.snippets("SELECT * FROM orders o JOIN |")
        #expect(snippets == ["customers c ON c.id = o.customer_id", "order_items oi ON oi.order_id = o.id"])
        let first = Self.complete("SELECT * FROM orders o JOIN cus|").items
        #expect(first.prefix(2).map(\.label) == ["customers c ON c.id = o.customer_id", "customers"], "declared joins before the plain table")
        #expect(first.first?.detail == "foreign key")
    }

    @Test func joinsQualifyWithTableNamesUnlessTheStatementUsesAliases() {
        #expect(Self.snippets("SELECT * FROM orders JOIN cus|") == ["customers ON customers.id = orders.customer_id"])
        #expect(Self.snippets("SELECT * FROM orders JOIN cus|", options: CompletionOptions(addsTableAliases: true))
            == ["customers c ON c.id = orders.customer_id"])
        #expect(Self.snippets("SELECT * FROM orders o JOIN customers c ON c.id = o.customer_id JOIN cus|").contains("customers c2 ON c2.id = c.referrer_id"),
                "a second alias for a table joined again")
    }

    @Test func tablesRelatedToAnySourceAndToItselfAreOffered() {
        let snippets = Self.snippets("SELECT * FROM order_items oi JOIN orders o ON o.id = oi.order_id JOIN customers c ON c.id = o.customer_id JOIN |")
        #expect(snippets.contains("customers c2 ON c2.id = c.referrer_id"))
        #expect(snippets.contains("customers c2 ON c2.referrer_id = c.id"))
        #expect(snippets.contains("order_items oi2 ON oi2.order_id = o.id"))
        #expect(snippets.contains("crm.contacts c2 ON c2.customer_id = c.id"))
        #expect(Self.snippets("SELECT * FROM customers JOIN cus|").contains("customers c ON c.id = customers.referrer_id"), "a self join needs an alias")
    }

    @Test func unconfirmedJoinsComeAfterThePlainTable() {
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop"],
                                    objectsByDatabase: ["shop": [.init(name: "orders", kind: .table), .init(name: "cities", kind: .table)]],
                                    relationshipsByTable: CompletionFixture.byTable([
                                        SchemaRelationship(from: TableKey(database: "shop", table: "orders"), fromColumns: ["city"],
                                                           to: TableKey(database: "shop", table: "cities"), toColumns: ["name"], confidence: 60)]))
        let items = Self.complete("SELECT * FROM orders o JOIN cit|", schema: schema).items
        #expect(items.map(\.label) == ["cities", "cities c ON c.name = o.city"])
        #expect(items.last?.detail == "relationship")
        let opened = Self.labels("SELECT * FROM orders o JOIN |", schema: schema)
        #expect(opened.prefix(2) == ["cities", "cities c ON c.name = o.city"], "still before unrelated tables")
        #expect(Self.complete("SELECT * FROM orders o JOIN |", schema: schema).missingColumns.isEmpty, "relationships need no columns")
    }

    @Test func columnsOfSeveralJoinWithAnd() {
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop"],
                                    objectsByDatabase: ["shop": [.init(name: "a", kind: .table), .init(name: "b", kind: .table)]],
                                    relationshipsByTable: CompletionFixture.byTable([
                                        SchemaRelationship(from: TableKey(database: "shop", table: "a"), fromColumns: ["x", "y"],
                                                           to: TableKey(database: "shop", table: "b"), toColumns: ["order", "y"], confidence: 100),
                                        SchemaRelationship(from: TableKey(database: "shop", table: "a"), fromColumns: ["x", "y"],
                                                           to: TableKey(database: "shop", table: "b"), toColumns: ["x"], confidence: 100)]))
        #expect(Self.snippets("select * from a join |", schema: schema) == ["b on b.`order` = a.x and b.y = a.y"], "a lopsided one is ignored")
        #expect(Self.labels("select * from a join |", schema: schema).first == "b on b.order = a.x and b.y = a.y")
        #expect(Self.snippets("SELECT * FROM a JOIN b ON |", schema: schema) == ["b.`order` = a.x AND b.y = a.y"])
    }

    @Test func noJoinWhereItsConditionIsAlreadyThere() {
        #expect(Self.snippets("SELECT * FROM orders o JOIN cus| ON 1 = 1").isEmpty)
        #expect(Self.snippets("SELECT * FROM orders o JOIN cus| c ON 1 = 1").isEmpty)
        #expect(!Self.snippets("SELECT * FROM orders o JOIN cus| WHERE 1 = 1").isEmpty)
        #expect(Self.snippets("SELECT * FROM orders o, cus|").isEmpty, "a comma takes no condition")
        #expect(Self.snippets("SELECT * FROM orders o NATURAL LEFT JOIN cus|").isEmpty)
        #expect(Self.snippets("SELECT * FROM orders o CROSS JOIN |").isEmpty)
        #expect(Self.labels("SELECT * FROM orders o CROSS JOIN |").first == "customers", "related tables still come first")
        #expect(!Self.snippets("SELECT * FROM orders o LEFT OUTER JOIN cus|").isEmpty)
    }

    static let unrelated: SchemaSnapshot = {
        func key(_ table: String) -> TableKey { TableKey(database: "shop", table: table) }
        func columns(_ key: String, _ names: String...) -> [ColumnInfo] {
            [CompletionFixture.column(key, key: "PRI")] + names.map { CompletionFixture.column($0) }
        }
        var columnsByTable: [TableKey: [ColumnInfo]] = [:]
        columnsByTable[key("orders")] = columns("id", "customer_id", "status")
        columnsByTable[key("customers")] = columns("id", "status")
        columnsByTable[key("shipments")] = columns("shipment_no", "order_id")
        columnsByTable[key("audit")] = [CompletionFixture.column("shipment_no"), CompletionFixture.column("status")]
        let objects = CompletionFixture.objects(.table, "orders", "customers", "shipments", "categories", "audit")
        return SchemaSnapshot(currentDatabase: "shop", databases: ["shop"], objectsByDatabase: ["shop": objects], columnsByTable: columnsByTable)
    }()

    @Test func namesStandInForRelationships() {
        let joins = Self.complete("SELECT * FROM orders o JOIN |", schema: Self.unrelated)
        #expect(joins.items.filter { $0.kind == .snippet }.map(\.label) == ["customers c ON c.id = o.customer_id", "shipments s ON s.order_id = o.id"])
        #expect(joins.items.first?.label == "customers", "names are no proof: the plain table comes first")
        #expect(Self.snippets("SELECT * FROM orders o JOIN customers c ON |", schema: Self.unrelated) == ["c.id = o.customer_id"], "not status = status")
        #expect(Self.labels("SELECT * FROM orders o JOIN customers c ON |", schema: Self.unrelated).first == "c.id = o.customer_id")
        #expect(Self.snippets("SELECT * FROM shipments s JOIN audit a ON |", schema: Self.unrelated) == ["a.shipment_no = s.shipment_no"])
        #expect(Self.snippets("SELECT * FROM customers c JOIN orders o ON |", schema: Self.unrelated) == ["o.customer_id = c.id"])
    }

    @Test func conditionsReachThroughDerivedTables() {
        #expect(Self.snippets("SELECT * FROM (SELECT customer_id AS cid, total FROM orders) d JOIN customers c ON |") == ["c.id = d.cid"])
        #expect(Self.snippets("WITH c AS (SELECT * FROM customers) SELECT * FROM orders o JOIN c ON |") == ["c.id = o.customer_id"])
    }

    @Test func onListsTheJoinedTableFirstAndNotTheTablesAfterIt() {
        let columns = Self.columns("SELECT * FROM orders o JOIN customers c ON | JOIN order_items oi ON oi.order_id = o.id")
        #expect(columns.first == "c.id")
        #expect(!columns.contains("line_no"))
        #expect(columns.contains("total"))
    }

    @Test func usingOffersSharedColumns() {
        #expect(Self.columns("SELECT * FROM orders JOIN customers USING (|") == ["id", "city"])
        #expect(Self.columns("SELECT * FROM orders JOIN customers USING (id, |") == ["city"])
        #expect(Self.complete("SELECT * FROM orders JOIN customers USING (|").autoOpen == .softly)
    }

    @Test func joinPartnersWithoutColumnsAreAskedFor() {
        let result = Self.complete("SELECT * FROM orders o JOIN unloaded u ON |")
        #expect(result.missingColumns == [TableKey(database: "shop", table: "unloaded")])
    }

    // MARK: Columns

    @Test func columnsOfEverySourceInOrderWithAliasesAfter() {
        let items = Self.complete("SELECT | FROM orders o").items
        #expect(items.prefix(6).map(\.label) == ["id", "customer_id", "city", "status", "total", "total_with_tax"])
        #expect(items[6].label == "o")
        #expect(items[6].kind == .alias)
        #expect(items[6].detail == "alias of orders")
        #expect(Self.item("SELECT | FROM orders", "orders")?.kind == .alias, "a table's own name qualifies too")
    }

    @Test func qualificationIsASetting() {
        let text = "SELECT | FROM orders o JOIN customers c ON c.id = o.customer_id"
        #expect(Self.columns(text) == ["o.id", "customer_id", "o.city", "status", "total", "total_with_tax", "c.id", "name", "c.city", "referrer_id"])
        #expect(Self.columns(text, options: CompletionOptions(qualification: .always)).allSatisfy { $0.contains(".") })
        #expect(Self.columns(text, options: CompletionOptions(qualification: .never)).allSatisfy { !$0.contains(".") })
        #expect(Self.snippets("SELECT * FROM orders o JOIN customers c ON |", options: CompletionOptions(qualification: .never)) == ["c.id = o.customer_id"],
                "whole conditions are always qualified")
    }

    @Test func aTypedQualifierIsNotRepeated() {
        let city = Self.items("SELECT c.ci| FROM orders o JOIN customers c ON c.id = o.customer_id", .column)
        #expect(city.map(\.insertText) == ["city"])
    }

    @Test func mergedColumnsAreListedOnce() {
        #expect(Self.columns("SELECT | FROM orders o JOIN customers c USING (id)").filter { $0.hasSuffix("id") && !$0.contains("_") } == ["id"])
        let natural = Self.columns("SELECT | FROM orders o NATURAL JOIN customers c")
        #expect(natural == ["id", "customer_id", "city", "status", "total", "total_with_tax", "name", "referrer_id"])
        #expect(Self.columns("SELECT cit| FROM orders o JOIN customers c USING (id)") == ["o.city", "c.city"])
    }

    @Test func sameTableOfTwoDatabasesQualifiesWithTheDatabase() {
        let schema = SchemaSnapshot(currentDatabase: "a", databases: ["a", "b"],
                                    objectsByDatabase: ["a": [.init(name: "t", kind: .table)], "b": [.init(name: "t", kind: .table)]],
                                    columnsByTable: [TableKey(database: "a", table: "t"): [CompletionFixture.column("x")],
                                                     TableKey(database: "b", table: "t"): [CompletionFixture.column("x")]])
        #expect(Self.columns("SELECT | FROM a.t JOIN b.t ON 1", schema: schema) == ["a.t.x", "b.t.x"])
    }

    @Test func outerColumnsComeAfterInnerOnesAndQualifiedWhereTheyAreHidden() {
        let columns = Self.columns("SELECT * FROM orders o WHERE EXISTS (SELECT 1 FROM customers c WHERE |)")
        #expect(columns == ["id", "name", "city", "referrer_id", "o.id", "customer_id", "o.city", "status", "total", "total_with_tax"])
    }

    @Test func aComparisonListsRelatedColumnsThenTheSameNameThenTheSameType() {
        let columns = Self.columns("SELECT * FROM orders o JOIN customers c ON c.city <> '' WHERE o.customer_id = |")
        #expect(columns.prefix(3) == ["c.id", "o.id", "referrer_id"], "the foreign key's target, then the other big integers")
        #expect(columns.last == "customer_id", "itself last")
        #expect(Self.columns("SELECT * FROM orders o JOIN customers c ON c.city <> '' WHERE o.city = |").prefix(2) == ["c.city", "name"])
        #expect(Self.columns("SELECT * FROM orders o JOIN customers c ON c.id = o.|").first == "customer_id", "after a dot too")
        #expect(Self.columns("SELECT * FROM orders o JOIN customers c ON o.customer_id = c.|").first == "id")
    }

    @Test func enumValuesComeFirstInAComparison() {
        let items = Self.complete("SELECT * FROM orders o WHERE o.status = |").items
        #expect(items.prefix(3).map(\.insertText) == ["'new'", "'paid'", "'can''t ship'"])
        #expect(items.first?.kind == .value)
        #expect(items.first?.detail == "status")
        #expect(Self.items("SELECT * FROM orders WHERE status IN (|", .value).count == 3)
        #expect(Self.items("SELECT * FROM orders WHERE status = pa|", .value).map(\.insertText) == ["'paid'"])
        #expect(Self.items("SELECT * FROM orders WHERE status = pa|", .value).first?.matchedRanges == [1..<3])
        #expect(Self.items("UPDATE orders SET status = |", .value).count == 3)
        #expect(Self.items("INSERT INTO orders (city, status) VALUES ('x', |", .value).count == 3)
        #expect(Self.items("SELECT * FROM orders WHERE status > |", .value).isEmpty)
        #expect(Self.items("SELECT * FROM orders WHERE city = |", .value).isEmpty)
    }

    @Test func enumDeclarationsAreReadAsTheServerWritesThem() {
        #expect(ColumnComparison.values(ofType: "enum('a','b')") == ["a", "b"])
        #expect(ColumnComparison.values(ofType: "SET('x','y,z',')')") == ["x", "y,z", ")"])
        #expect(ColumnComparison.values(ofType: "enum('it''s','','\\\\')") == ["it's", "", "\\"])
        #expect(ColumnComparison.values(ofType: "enum('''')") == ["'"])
        #expect(ColumnComparison.values(ofType: "enum('a\\nb')") == ["a\nb"])
        #expect(ColumnComparison.values(ofType: "enum('吉','é')") == ["吉", "é"])
        for type in ["int", "varchar(3)", "enum", "enum(", "enum('", "enum('a", "enum('a\\", "settings", ""] {
            #expect(ColumnComparison.values(ofType: type).isEmpty, "\(type)")
        }
    }

    // MARK: Lists

    @Test func groupByOffersTheSelectedColumnsFirst() {
        let text = "SELECT o.city, c.name AS who, DATE(o.total) AS d, COUNT(*) AS n FROM orders o JOIN customers c ON c.id = o.customer_id GROUP BY |"
        let result = Self.complete(text)
        #expect(result.items.first?.insertText == "o.city, c.name, d")
        #expect(result.items.first?.kind == .snippet)
        #expect(result.items.dropFirst().prefix(3).map(\.insertText) == ["o.city", "c.name", "d"])
        #expect(!result.items.contains { $0.label == "n" })
        #expect(result.autoOpen == .softly)
        #expect(Self.columns("SELECT city, name, COUNT(*) FROM customers GROUP BY city, |").first == "name")
        #expect(!Self.columns("SELECT city, name, COUNT(*) FROM customers GROUP BY city, |").contains("city"))
        #expect(Self.snippets("SELECT city, name, COUNT(*) FROM customers GROUP BY city, |").isEmpty)
        #expect(Self.snippets("SELECT *, COUNT(*) FROM customers GROUP BY |").isEmpty)
        #expect(Self.snippets("SELECT YEAR(id), name FROM customers GROUP BY |") == ["YEAR(id), name"])
        #expect(Self.snippets("SELECT name, COUNT(*) FROM customers GROUP BY n|").isEmpty, "a list is offered only before a name is typed")
    }

    @Test func orderByAndHavingOfferOutputAliases() {
        let order = Self.complete("SELECT city, COUNT(*) AS n FROM orders GROUP BY city ORDER BY |").items
        #expect(order.first?.label == "n")
        #expect(order.first?.detail == "output")
        #expect(Self.labels("SELECT city, COUNT(*) AS n FROM orders GROUP BY city HAVING |").first == "n")
        #expect(!Self.labels("SELECT city, COUNT(*) AS n FROM orders WHERE |").contains("n"))
        #expect(!Self.columns("SELECT * FROM customers ORDER BY name, |").contains("name"))
    }

    @Test func insertOffersItsColumns() {
        let result = Self.complete("INSERT INTO orders (|")
        #expect(result.items.first?.insertText == "customer_id, city, status, total", "no AUTO_INCREMENT and no generated column")
        #expect(result.items.first?.kind == .snippet)
        #expect(result.autoOpen == .softly)
        #expect(Self.columns("INSERT INTO orders (|") == ["id", "customer_id", "city", "status", "total"])
        #expect(Self.columns("INSERT INTO orders (city, |") == ["id", "customer_id", "status", "total"])
        #expect(Self.snippets("INSERT INTO orders (city, |").isEmpty)
        #expect(Self.columns("INSERT INTO orders (cit|) VALUES (1)", options: CompletionOptions(qualification: .always)) == ["city"])
        #expect(Self.columns("INSERT INTO orders (city, total) SELECT | FROM customers") == ["id", "name", "city", "referrer_id"], "not the target's")
    }

    @Test func setOffersTheColumnsNotSetYet() {
        #expect(Self.columns("UPDATE orders SET |") == ["id", "customer_id", "city", "status", "total"])
        #expect(Self.columns("UPDATE orders SET city = 'x', |") == ["id", "customer_id", "status", "total"])
        #expect(Self.complete("UPDATE orders SET |").autoOpen == .softly)
        #expect(Self.columns("UPDATE orders o JOIN customers c ON c.id = o.customer_id SET cit|") == ["o.city", "c.city"])
        #expect(Self.columns("INSERT INTO orders (id) VALUES (1) ON DUPLICATE KEY UPDATE cit|", options: CompletionOptions(qualification: .always)) == ["city"])
    }

    @Test func definitionsOfferTheTablesColumns() {
        #expect(Self.columns("ALTER TABLE customers DROP COLUMN |") == ["id", "name", "city", "referrer_id"])
        #expect(Self.columns("CREATE INDEX i ON customers (name, |") == ["id", "city", "referrer_id"])
        #expect(Self.columns("CREATE TABLE t (a INT, b INT, KEY (a, |") == ["b"])
        #expect(Self.columns("CREATE TABLE t (a INT, b INT, FOREIGN KEY (|") == ["a", "b"])
        #expect(Self.columns("CREATE TABLE t (a INT, b INT, FOREIGN KEY (a) REFERENCES customers (|").first == "id")
        #expect(Self.columns("CREATE TABLE t (a INT, b INT, FOREIGN KEY (a, b) REFERENCES shop.customers (id, |").first == "name")
    }

    @Test func fixedListsOfferTheirValues() {
        #expect(Self.labels("CREATE TABLE t (a varch|").first == "varchar" || Self.labels("CREATE TABLE t (a varch|").first == "VARCHAR")
        #expect(Self.labels("CREATE TABLE t (a INT) ENGINE = inno|").first == "InnoDB")
        #expect(Self.labels("SELECT INTERVAL 1 da|").first == "DAY")
        #expect(Self.item("SELECT INTERVAL 1 da|", "DAY")?.trailingSpace == false)
        #expect(Self.labels("ALTER TABLE orders CONVERT TO CHARACTER SET utf8mb4|").contains("utf8mb4"))
        #expect(Self.labels("SELECT SUM(total) OVER | FROM orders WINDOW w AS (ORDER BY id)").contains("w"))
    }

    // MARK: Without a FROM

    @Test func beforeFromTheColumnsOfEveryLoadedTable() {
        #expect(!Self.labels("SELECT |").contains("quantity"))
        #expect(!Self.labels("SELECT q|").contains("quantity"))
        let quantity = Self.item("SELECT qu|", "quantity")
        #expect(quantity?.detail == "int · order_items")
        #expect(quantity?.insertText == "quantity")
        #expect(Self.complete("SELECT |").narrowed(in: "SELECT quan", cursor: 11)?.items.contains { $0.label == "quantity" } == true)
        #expect(!Self.labels("SELECT em|").contains("email"), "only the current database")
        #expect(!Self.labels("SELECT qu| FROM orders").contains("quantity"))
        #expect(Self.complete("SELECT |").autoOpen == .whenTyping)
    }

    // MARK: Functions by clause

    @Test func aggregatesOnlyWhereTheServerTakesThem() {
        #expect(Self.labels("SELECT su| FROM orders").contains("SUM"))
        #expect(Self.labels("SELECT * FROM orders GROUP BY city HAVING su|").contains("SUM"))
        #expect(!Self.labels("SELECT * FROM orders WHERE su|").contains("SUM"))
        #expect(Self.labels("SELECT * FROM orders WHERE su|", invocation: 2).contains("SUM"), "everything when asked again")
        #expect(Self.labels("SELECT row_n| FROM orders").contains("ROW_NUMBER"))
        #expect(!Self.labels("SELECT * FROM orders WHERE row_n|").contains("ROW_NUMBER"))
        #expect(Self.labels("SELECT * FROM orders WHERE dat|").contains("DATE_FORMAT"))
    }

    @Test func askingAgainWidens() {
        let labels = Self.labels("SELECT * FROM orders WHERE |", invocation: 2)
        #expect(labels.contains("crm.leads"))
        #expect(labels.contains("ROW_NUMBER"))
        #expect(labels.contains("AUTO_INCREMENT"))
        #expect(labels.first == "id", "what fits still comes first")
    }

    // MARK: Opening

    static let immediately = [
        "SELECT * FROM |", "SELECT * FROM orders o JOIN |", "UPDATE |", "CALL |", "USE |", "DESC |", "INSERT INTO |",
    ]
    static let softly = [
        "SELECT * FROM orders WHERE |", "SELECT * FROM orders WHERE id = 1 AND |", "SELECT * FROM orders ORDER BY |",
        "SELECT * FROM orders ORDER BY id, |", "SELECT | FROM orders", "SELECT id, | FROM orders", "SELECT city FROM orders GROUP BY |",
        "SELECT city FROM orders GROUP BY city HAVING |",
    ]
    static let whenTyping = [
        "SELECT * FROM orders WHERE id = |", "SELECT * FROM orders WHERE id + |", "SELECT |", "SELECT * FROM unloaded WHERE |",
        "SELECT * FROM orders |", "|", "SELECT COUNT(|) FROM orders", "SELECT o.| FROM orders o", "SELECT 1 + | FROM orders",
        "RENAME TABLE orders TO |",
    ]

    @Test func listsOpenByThemselvesWhereANameIsExpected() {
        for text in Self.immediately { #expect(Self.complete(text).autoOpen == .immediately, "\(text)") }
        for text in Self.softly { #expect(Self.complete(text).autoOpen == .softly, "\(text)") }
        for text in Self.whenTyping { #expect(Self.complete(text).autoOpen == .whenTyping, "\(text)") }
    }

    // MARK: Names at the cursor

    @Test func backQuotedNamesTakeNamesOnly() {
        let items = Self.complete("SELECT `| FROM orders").items
        #expect(!items.isEmpty)
        #expect(items.allSatisfy { $0.kind != .keyword && $0.kind != .function && $0.kind != .snippet })
        #expect(Self.columns("SELECT `cit|` FROM orders o JOIN customers c ON 1") == ["`o`.`city`", "`c`.`city`"])
        #expect(Self.item("SELECT `tax|`", "tax_of")?.insertText == "`tax_of`()")
    }

    @Test func doubleQuotesQuoteNamesUnderAnsiQuotesOnly() throws {
        #expect(Self.complete("SELECT * FROM \"ord|").items.isEmpty)
        let options = CompletionOptions(lexingMode: SQLLexingMode(backslashEscapes: true, ansiQuotes: true))
        let result = Self.complete("SELECT * FROM \"or|\"", options: options)
        #expect(result.prefix == "or")
        #expect(result.items.contains { $0.insertText == "`orders`" })
        let narrowed = try #require(result.narrowed(in: "SELECT * FROM \"orders\"" as NSString, cursor: 21))
        #expect(narrowed.replacementRange == 14..<22)
        #expect(narrowed.items.first?.label == "orders")
    }

    @Test func reservedAndUnusualNamesAreQuoted() {
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop"], objectsByDatabase: ["shop": [.init(name: "t", kind: .table)]],
                                    columnsByTable: [TableKey(database: "shop", table: "t"): ["order", "吉隆坡", "my col", "a`b", "plain"].map { CompletionFixture.column($0) }])
        #expect(Self.columns("SELECT | FROM t", schema: schema) == ["`order`", "`吉隆坡`", "`my col`", "`a``b`", "plain"])
        #expect(Self.columns("SELECT | FROM t", schema: schema, options: CompletionOptions(qualification: .always)).first == "t.`order`")
        #expect(Self.columns("SELECT 吉| FROM t", schema: schema) == ["`吉隆坡`"])
        #expect(Self.snippets("INSERT INTO t (|", schema: schema) == ["`order`, `吉隆坡`, `my col`, `a``b`, plain"])
    }

    // MARK: Values outside queries, tables that are no views

    @Test func noAggregatesWhereThereAreNoRows() {
        for text in ["SET @x = |", "DO |", "CREATE TABLE t (a INT, CHECK (|", "CREATE FUNCTION f() RETURNS INT RETURN |"] {
            let labels = Set(Self.labels(text))
            #expect(labels.contains("CONCAT") && labels.isDisjoint(with: ["SUM", "COUNT", "ROW_NUMBER"]), "\(text)")
        }
        #expect(Self.labels("SET @x = (SELECT |").contains("SUM"))
        #expect(Self.labels("SET @x = su|", invocation: 2).contains("SUM"), "asked twice, everything is offered")
    }

    @Test func tablesThatMustBeNoViews() {
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop", "crm"],
                                    objectsByDatabase: ["shop": [.init(name: "orders", kind: .table), .init(name: "orders_view", kind: .view)],
                                                        "crm": [.init(name: "contacts", kind: .table), .init(name: "contacts_view", kind: .view)]],
                                    columnsByTable: [:])
        for text in ["TRUNCATE |", "TRUNCATE TABLE |", "DROP TABLE |", "DROP TABLE a, |", "ALTER TABLE |", "CREATE INDEX i ON |", "CREATE TABLE t LIKE |",
                     "CREATE TABLE t (a INT REFERENCES |", "CREATE TRIGGER t BEFORE INSERT ON |"] {
            let labels = Self.labels(text, schema: schema)
            #expect(labels.contains("orders") && !labels.contains("orders_view"), "\(text)")
        }
        #expect(Self.labels("DROP TABLE crm.|", schema: schema) == ["contacts"])
        #expect(!Self.labels("DROP TABLE conta|", schema: schema).contains("crm.contacts_view"))
        for text in ["INSERT INTO |", "SHOW CREATE TABLE |", "SELECT * FROM |", "LOCK TABLES |", "DROP VIEW |"] {
            #expect(Self.labels(text, schema: schema).contains("orders_view"), "\(text)")
        }
    }

    // MARK: Names of the query's own tables

    @Test func lockedAndDeletedTablesAreThoseOfTheQuery() {
        func names(_ text: String) -> [String] {
            Self.complete(text).items.filter { $0.kind != .keyword }.map(\.insertText)
        }
        #expect(names("SELECT * FROM orders o JOIN customers ON o.customer_id = customers.id FOR UPDATE OF |") == ["o", "customers"])
        #expect(names("SELECT * FROM orders o JOIN customers c ON o.customer_id = c.id FOR UPDATE OF o, |") == ["o", "c"])
        #expect(names("SELECT * FROM (SELECT 1) d, orders o FOR SHARE OF |") == ["o"], "a derived table has no rows to lock")
        #expect(names("DELETE | FROM orders o JOIN customers c ON o.customer_id = c.id") == ["o", "c"])
        #expect(names("DELETE o, | FROM orders o JOIN customers c ON o.customer_id = c.id") == ["o", "c"])
        #expect(names("DELETE o, c| FROM orders o JOIN customers c ON o.customer_id = c.id").first == "c")
        #expect(names("DELETE shop.| FROM shop.orders, crm.contacts") == ["orders"])
        #expect(names("DELETE | ").isEmpty)
        #expect(Self.labels("DELETE |").contains("FROM"))
        #expect(Self.complete("SELECT * FROM orders o FOR UPDATE OF |").autoOpen == .immediately)
        #expect(Self.complete("DELETE | FROM orders o").autoOpen == .whenTyping, "FROM follows as often")
        #expect(Self.complete("SELECT * FROM orders o FOR UPDATE OF |").missingColumns.isEmpty, "no columns are needed")
    }

    /// Review 5: as the reviewer wrote it.
    @Test func aColumnTypedInFullBeatsOneUsedLately() {
        let columns = ["city_code", "city", "name_first", "name"].map { CompletionFixture.column($0) }
        let schema = SchemaSnapshot(currentDatabase: "shop", databases: ["shop"], objectsByDatabase: ["shop": CompletionFixture.objects(.table, "customers")],
                                    columnsByTable: [TableKey(database: "shop", table: "customers"): columns])
        let options = CompletionOptions(usage: CompletionUsage(counts: ["city_code": 900, "name_first": 900]))
        for (typed, expected) in [("city", "city"), ("CITY", "city"), ("name", "name"), ("Name", "name")] {
            #expect(Self.complete("SELECT \(typed)|", schema: schema, options: options).items.first?.label == expected, "\(typed)")
        }
    }
}

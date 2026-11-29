import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// Smaller findings of the engine review (7).
@Suite("Completion details")
struct CompletionDetailsTests {
    private static func complete(_ text: String, schema: SchemaSnapshot = CompletionFixture.schema, options: CompletionOptions = CompletionOptions(),
                                 invocation: Int = 0) -> CompletionResult {
        CompletionCandidatesTests.complete(text, schema: schema, options: options, invocation: invocation)
    }

    private static func labels(_ text: String, schema: SchemaSnapshot) -> [String] { complete(text, schema: schema).items.map(\.label) }

    private static func item(_ text: String, _ label: String, options: CompletionOptions) -> CompletionItem? {
        complete(text, options: options).items.first { $0.label == label }
    }

    private static func snippets(_ text: String) -> [String] { CompletionCandidatesTests.snippets(text) }

    @Test func namesWithoutLettersAreNotOffered() {
        for text in ["SELECT | FROM ``", "SELECT * FROM `` WHERE |", "SELECT * FROM orders ORDER BY |"] {
            #expect(Self.complete(text, invocation: 2).items.allSatisfy { !$0.label.isEmpty && !$0.insertText.isEmpty }, "\(text)")
        }
        #expect(Self.complete("SELECT `` AS a, `` FROM orders GROUP BY |").items.allSatisfy { !$0.label.isEmpty })
    }

    @Test func aliasesAreAddedOnlyWhereTheGrammarTakesThem() {
        let options = CompletionOptions(addsTableAliases: true)
        #expect(Self.item("TABLE ord|", "orders", options: options)?.insertText == "orders")
        #expect(Self.item("SELECT * FROM orders UNION TABLE ord|", "orders", options: options)?.insertText == "orders")
        #expect(Self.item("SELECT * FROM ord| PARTITION (p0)", "orders", options: options)?.insertText == "orders")
        #expect(Self.item("SELECT * FROM orders FOR UPDATE OF ord|", "orders", options: options)?.insertText == "orders")
        #expect(Self.item("SELECT * FROM orders o FOR UPDATE OF o|", "o", options: options)?.insertText == "o", "its alias is its only name there")
        #expect(Self.item("SELECT * FROM ord| FORCE INDEX (i)", "orders", options: options)?.insertText == "orders o")
        #expect(Self.snippets("SELECT * FROM orders o JOIN cus| PARTITION (p0)").isEmpty)
    }

    @Test func equalNaturalOrderIsDecidedByTheName() {
        let names = ["t1", "t01", "t001", "t0001"]
        var orders = Set<[String]>()
        for _ in 0..<40 {
            let shuffled = names.shuffled()
            var columns: [TableKey: [ColumnInfo]] = [:]
            for name in shuffled { columns[TableKey(database: "s", table: name)] = [CompletionFixture.column("shared_id")] }
            let schema = SchemaSnapshot(currentDatabase: "s", databases: ["s"], objectsByDatabase: ["s": CompletionFixture.objectList(.table, shuffled)], columnsByTable: columns)
            orders.insert(Self.complete("SELECT shared|", schema: schema).items.compactMap(\.detail) + Self.labels("SELECT * FROM |", schema: schema))
        }
        #expect(orders.count == 1, "\(orders.prefix(3))")
        #expect(Self.labels("SELECT * FROM |", schema: SchemaSnapshot(currentDatabase: "s", databases: [], objectsByDatabase: ["s": CompletionFixture.objectList(.table, names.reversed())]))
            == ["t1", "t01", "t001", "t0001"])
    }

    @Test func longLabelsAreMatchedByTheirStart() {
        let long = String(repeating: "ab", count: 4_000)
        #expect(CompletionMatcher.match(long, CompletionNeedle("aba")) == .prefix)
        #expect(CompletionMatcher.match(long + "_zz", CompletionNeedle("zz")) == .none)
        #expect(CompletionMatcher.match(long, CompletionNeedle(String(repeating: "ab", count: 100))) == .prefix)
        #expect(CompletionMatcher.match(long, CompletionNeedle(String(long.prefix(CompletionKeys.maxLabelBytes)))) == .prefix, "not all of it")
        #expect(CompletionMatcher.matchedRanges(in: long, CompletionNeedle("bab")) == [1..<4])
        let name = String(repeating: "é", count: 128)
        #expect(CompletionMatcher.match(name, CompletionNeedle(name)) == .whole, "as long as any name")
    }

    @Test func shadowedSourcesStayLinear() async {
        let growth = await measureGrowth(size: 250, make: { count -> (String, Int) in
            let sources = (0..<count).map { "customers t\($0)" }.joined(separator: ", ")
            let text = "SELECT * FROM \(sources) WHERE EXISTS (SELECT 1 FROM customers t0 WHERE "
            return (text, (text as NSString).length)
        }, run: { CompletionEngine.complete(text: $0.0, cursor: $0.1, schema: CompletionFixture.schema).items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func manyCommonTablesInManyBlocksStayLinear() async {
        let growth = await measureGrowth(size: 200, make: { count -> (String, Int) in
            let tables = (0..<count).map { "t\($0) AS (SELECT * FROM customers)" }.joined(separator: ", ")
            let sources = (0..<count).map { "(SELECT * FROM t\($0)) d\($0)" }.joined(separator: ", ")
            let text = "WITH \(tables) SELECT  FROM \(sources)"
            return (text, (text as NSString).range(of: "SELECT  FROM").location + 7)
        }, run: { CompletionEngine.complete(text: $0.0, cursor: $0.1, schema: CompletionFixture.schema).items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func usageIsPreparedOncePerValue() {
        // The last value is kept process-wide, and other tests use theirs meanwhile: one of a few tries meets its own.
        let usage = CompletionUsage(counts: ["city": 3, "a name of this test": 1])
        let isKept = (0..<200).contains { _ in CompletionUsageIndex.index(of: usage) === CompletionUsageIndex.index(of: usage) }
        #expect(isKept)
        let other = CompletionUsageIndex.index(of: CompletionUsage(counts: ["city": 3, "b": 1]))
        #expect(other !== CompletionUsageIndex.index(of: usage))
        #expect(CompletionUsageIndex.index(of: .none).isEmpty)
    }

    /// DESC leads a statement, which needs a table, or ends a sort key, which needs nothing.
    @Test func descDependsOnWhereItStands() throws {
        for text in ["desc|", "DESC|", "SELECT 1; desc|", "|"] {
            let item = try #require(Self.complete(text, invocation: 2).items.first { $0.label.uppercased() == "DESC" && $0.kind == .keyword }, "\(text)")
            #expect(item.trailingSpace && item.continues, "\(text): a table follows")
        }
        for text in ["SELECT * FROM orders ORDER BY id desc|", "SELECT * FROM orders ORDER BY id |", "SELECT * FROM orders ORDER BY id, city DESC|"] {
            let item = try #require(Self.complete(text).items.first { $0.label.uppercased() == "DESC" }, "\(text)")
            #expect(!item.trailingSpace && !item.continues, "\(text): a comma or the end follows")
        }
        #expect(KeywordItems.item("DESC", relevance: 1, place: .statementStart).trailingSpace, "as a dialect that offers it there needs it")
        #expect(KeywordItems.item("DESCRIBE", relevance: 1, place: .statementStart).continues)
        #expect(!KeywordItems.item("COMMIT", relevance: 1, place: .statementStart).trailingSpace, "other statements stay as they are")
        #expect(!KeywordItems.item("DEFAULT", relevance: 1, place: .operand).trailingSpace)
        #expect(KeywordItems.item("DEFAULT", relevance: 1, place: .other).trailingSpace)
    }
}

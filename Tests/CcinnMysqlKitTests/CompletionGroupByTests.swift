import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// What GROUP BY offers of the SELECT list (engine review 3): only what the server takes as a grouping item, as written
/// but without comments.
@Suite("Completion of GROUP BY")
struct CompletionGroupByTests {
    private static func items(_ text: String) -> [CompletionItem] { CompletionCandidatesTests.complete(text).items }

    /// What the list would insert, its snippet first, then the single outputs it starts with.
    private static func snippet(_ text: String) -> String? { items(text).first { $0.kind == .snippet }?.insertText }

    private static func offers(_ text: String, _ insertText: String) -> Bool { items(text).contains { $0.insertText == insertText } }

    @Test func commentsAreNotCopied() {
        #expect(Self.snippet("SELECT city -- c\n + 1, status FROM orders GROUP BY |") == "city + 1, status")
        #expect(Self.snippet("SELECT city -- c\n + 1, status FROM orders GROUP BY | HAVING 1") == "city + 1, status")
        #expect(Self.snippet("SELECT city/* x */+/* y */1 /* z */, status FROM orders GROUP BY |") == "city + 1, status")
        #expect(Self.snippet("SELECT city # c\n, status FROM orders GROUP BY |") == "city, status")
        #expect(Self.snippet("SELECT city + /*! 1 */ 2, status FROM orders GROUP BY |") == nil, "the server runs what is in there")
    }

    @Test func literalsStayAsTheyAre() {
        #expect(Self.snippet("SELECT CONCAT(city, 'a\n\nb'), status FROM orders GROUP BY |") == "CONCAT(city, 'a\n\nb'), status")
        #expect(Self.snippet("SELECT CONCAT(city,  'a  -- b'), status FROM orders GROUP BY |") == "CONCAT(city, 'a  -- b'), status")
        let item = Self.items("SELECT CONCAT(city, 'a\n\nb'), status FROM orders GROUP BY |").first { $0.kind == .snippet }
        #expect(item?.label.contains("\n") == false, "a label is one line")
    }

    @Test func windowFunctionsAreNoGroupingItems() {
        for text in ["SELECT city, ROW_NUMBER() OVER (ORDER BY id), COUNT(*) FROM orders GROUP BY |", "SELECT city, SUM(total) OVER () AS s FROM orders GROUP BY |",
                     "SELECT city, 1 + SUM(total) OVER w AS s FROM orders WINDOW w AS (ORDER BY id) GROUP BY |"] {
            #expect(Self.snippet(text) == nil, "\(text)")
            #expect(!Self.items(text).contains { $0.label == "s" }, "\(text)")
            #expect(!Self.items(text).contains { $0.insertText.contains("OVER") }, "\(text)")
            #expect(Self.offers(text, "city"), "\(text)")
        }
    }

    @Test func constantsAreNotPositions() {
        #expect(Self.snippet("SELECT city, 0, COUNT(*) FROM orders GROUP BY |") == nil, "one column is left: it is listed by itself")
        #expect(Self.snippet("SELECT city, 1, status, 'x', -2, NULL, TRUE FROM orders GROUP BY |") == "city, status")
        #expect(!Self.offers("SELECT city, 0 AS zero FROM orders GROUP BY |", "zero"), "a constant groups nothing")
        #expect(Self.snippet("SELECT city, (1), status FROM orders GROUP BY |") == "city, status")
    }

    @Test func expressionsTheServerWouldReadDifferentlyAreNotRepeated() {
        for text in ["SELECT city, (SELECT MAX(id) FROM customers), status FROM orders GROUP BY |", "SELECT city, @n := @n + 1, status FROM orders GROUP BY |",
                     "SELECT city, total + ?, status FROM orders GROUP BY |"] {
            #expect(Self.snippet(text) == nil, "\(text)")
            #expect(Self.offers(text, "city") && Self.offers(text, "status"), "\(text)")
        }
        #expect(Self.offers("SELECT city, (SELECT MAX(id) FROM customers) AS m FROM orders GROUP BY |", "m"), "its alias may be grouped by")
    }

    /// The server looks for a column before it looks for an alias.
    @Test func anAliasThatIsAColumnsNameIsWrittenOut() {
        let text = "SELECT DATE(city) AS city, status, COUNT(*) FROM orders GROUP BY |"
        #expect(Self.snippet(text) == "DATE(city), status")
        let first = Self.items(text).first { $0.kind != .snippet }
        #expect(first?.insertText == "DATE(city)")
        #expect(!Self.items(text).contains { $0.kind == .alias && $0.label == "city" })
        #expect(Self.snippet("SELECT DATE(id) AS d, status FROM orders GROUP BY |") == "d, status")
    }

    @Test func whatIsListedIsNotOfferedAgain() async {
        #expect(!Self.offers("SELECT city, status, COUNT(*) FROM orders GROUP BY city, |", "city"))
        let growth = await measureGrowth(size: 60, make: { count -> (String, Int) in
            let outputs = (0..<count).map { "o.c\($0)" }.joined(separator: ", ")
            let text = "SELECT \(outputs) FROM orders o GROUP BY \(outputs), "
            return (text, (text as NSString).length)
        }, run: { CompletionEngine.complete(text: $0.0, cursor: $0.1, schema: CompletionFixture.schema).items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func pathsOverManySourcesStayLinear() async {
        let growth = await measureGrowth(size: 60, make: { count -> (String, Int) in
            let outputs = (0..<count).map { "t\($0).city, nosuch\($0), \($0) + id AS a\($0)" }.joined(separator: ", ")
            let sources = (0..<count).map { "orders t\($0)" }.joined(separator: ", ")
            let text = "SELECT \(outputs) FROM \(sources) GROUP BY "
            return (text, (text as NSString).length)
        }, run: { CompletionEngine.complete(text: $0.0, cursor: $0.1, schema: CompletionFixture.schema).items.count })
        #expect(growth.isLinear, "\(growth)")
    }

    @Test func listedSortKeysStayLinear() async {
        let growth = await measureGrowth(size: 60, make: { count -> (String, Int) in
            let outputs = (0..<count).map { "\($0) AS a\($0)" }.joined(separator: ", ")
            let keys = (0..<count).map { "a\($0)" }.joined(separator: ", ")
            let text = "SELECT \(outputs) FROM orders o ORDER BY \(keys), "
            return (text, (text as NSString).length)
        }, run: { CompletionEngine.complete(text: $0.0, cursor: $0.1, schema: CompletionFixture.schema).items.count })
        #expect(growth.isLinear, "\(growth)")
    }
}

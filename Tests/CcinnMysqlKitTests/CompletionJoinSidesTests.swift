import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// Which sources a join condition can name (engine review 4): the two sides of its own JOIN.
@Suite("Completion of join sides")
struct CompletionJoinSidesTests {
    private static func snippets(_ text: String) -> [String] { CompletionCandidatesTests.snippets(text) }
    private static func columns(_ text: String) -> [String] { CompletionCandidatesTests.columns(text) }

    @Test func joinBindsTighterThanTheComma() {
        #expect(Self.snippets("SELECT * FROM orders o, customers c JOIN order_items i ON |").isEmpty, "o is not a side of this join")
        #expect(Self.columns("SELECT * FROM orders o, customers c JOIN order_items i ON |").contains("name"))
        #expect(!Self.columns("SELECT * FROM orders o, customers c JOIN order_items i ON |").contains("total"))
        #expect(Self.snippets("SELECT * FROM customers c, orders o JOIN order_items i ON |") == ["i.order_id = o.id"])
        #expect(Self.snippets("SELECT * FROM orders o, customers c JOIN |").allSatisfy { !$0.contains("o.id") })
        #expect(Self.snippets("SELECT * FROM customers c, orders o JOIN |").contains("order_items oi ON oi.order_id = o.id"))
        #expect(Self.columns("SELECT * FROM orders o, customers c JOIN order_items i ON i.order_id = |").allSatisfy { !$0.contains("total") })
        #expect(Self.columns("SELECT * FROM orders o, customers c JOIN order_items i ON 1 WHERE |").contains("total"), "WHERE sees them all")
    }

    @Test func aParenthesisedJoinSeesOnlyItsOwnSources() {
        #expect(Self.snippets("SELECT * FROM orders o JOIN (customers c JOIN order_items i ON |) ON 1").isEmpty)
        #expect(Self.snippets("SELECT * FROM orders o JOIN (customers c JOIN |) ON 1").allSatisfy { !$0.contains("o.") })
        #expect(Self.snippets("SELECT * FROM customers c JOIN (orders o JOIN order_items i ON |) ON 1") == ["i.order_id = o.id"])
        let outer = Self.snippets("SELECT * FROM customers c JOIN (orders o JOIN order_items i ON i.order_id = o.id) ON |")
        #expect(outer == ["o.customer_id = c.id"], "both sides of the outer join; not i with o, which are one side")
        #expect(Self.columns("SELECT * FROM customers c JOIN (orders o JOIN order_items i ON i.order_id = o.id) ON |").contains("name"))
    }

    @Test func conditionsInParenthesesBelongToTheirJoin() {
        #expect(!Self.columns("SELECT * FROM orders o, customers c JOIN order_items i ON (i.order_id = 1 AND |").contains("total"))
        #expect(Self.columns("SELECT * FROM orders o JOIN customers c ON (c.id = 1 AND (|").contains("total"))
        #expect(Self.columns("SELECT * FROM orders o JOIN customers c ON COALESCE(c.id, |").contains("total"))
        #expect(Self.columns("SELECT * FROM customers c JOIN orders o ON o.id IN (SELECT i.order_id FROM order_items i WHERE |").contains("total"), "a subquery sees outwards")
    }

    @Test func nestedJoinsCloseLikeParentheses() {
        #expect(Self.snippets("SELECT * FROM customers c LEFT JOIN orders o JOIN order_items i ON | ON 1") == ["i.order_id = o.id"])
        #expect(!Self.columns("SELECT * FROM customers c LEFT JOIN orders o JOIN order_items i ON | ON 1").contains("name"), "c waits for its own ON")
        let outer = Self.snippets("SELECT * FROM customers c LEFT JOIN orders o JOIN order_items i ON i.order_id = o.id ON |")
        #expect(outer == ["o.customer_id = c.id"])
        #expect(Self.snippets("SELECT * FROM customers c JOIN orders o JOIN order_items i ON |") == ["i.order_id = o.id"],
                "a JOIN without a condition is a cross join")
        #expect(Self.columns("SELECT * FROM customers c JOIN orders o JOIN order_items i ON |").contains("name"))
    }

    @Test func chainsSeeEverythingBeforeThem() {
        let text = "SELECT * FROM customers c JOIN orders o ON o.customer_id = c.id LEFT JOIN order_items i ON |"
        #expect(Self.snippets(text) == ["i.order_id = o.id"])
        #expect(Self.columns(text).contains("name"))
        #expect(Self.snippets("SELECT * FROM customers c JOIN orders o USING (id) JOIN order_items i ON |") == ["i.order_id = o.id"])
        #expect(Self.snippets("UPDATE orders o JOIN customers c ON |") == ["c.id = o.customer_id"])
        #expect(Self.snippets("SELECT * FROM orders o NATURAL JOIN customers c JOIN order_items i ON |") == ["i.order_id = o.id"])
        #expect(Self.snippets("DELETE o FROM orders o JOIN customers c ON |") == ["c.id = o.customer_id"])
    }

    @Test func usingSharesColumnsOfItsOwnSides() {
        #expect(Self.columns("SELECT * FROM orders o, contacts x JOIN customers c USING (|").isEmpty, "the comma keeps orders out")
        #expect(Self.columns("SELECT * FROM unloaded u, orders o JOIN customers c USING (|") == ["id", "city"])
        #expect(Self.columns("SELECT * FROM orders o JOIN (customers c JOIN order_items i USING (|)) ON 1").isEmpty)
    }

    @Test func manyJoinsStayLinear() async {
        let growth = await measureGrowth(size: 60, make: { count -> (String, Int) in
            let joins = (0..<count).map { "JOIN customers c\($0) ON c\($0).id = o.customer_id" }.joined(separator: " ")
            let text = "SELECT * FROM orders o \(joins) JOIN order_items i ON "
            return (text, (text as NSString).length)
        }, run: { CompletionEngine.complete(text: $0.0, cursor: $0.1, schema: CompletionFixture.schema).items.count })
        #expect(growth.isLinear, "\(growth)")
    }
}

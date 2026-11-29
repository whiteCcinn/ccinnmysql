import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// What accepting a suggestion does to the text (engine review 2): it replaces the name being completed and nothing else,
/// whether the list is the engine's answer or narrowed from one.
@Suite("Completion edits")
struct CompletionEditTests {
    private static func split(_ marked: String) -> (text: String, cursor: Int) {
        (marked.replacingOccurrences(of: "|", with: ""), (marked as NSString).range(of: "|").location)
    }

    private static func complete(_ marked: String, options: CompletionOptions = CompletionOptions()) -> CompletionResult {
        let (text, cursor) = split(marked)
        return CompletionEngine.complete(CompletionRequest(text: text, cursor: cursor), schema: CompletionFixture.schema, options: options)
    }

    /// The text after accepting `item` as the editor does.
    private static func accepting(_ item: CompletionItem, of result: CompletionResult, in text: String) -> String {
        let source = text as NSString
        let range = NSRange(location: result.replacementRange.lowerBound, length: result.replacementRange.count)
        let end = NSMaxRange(range)
        let follows = end < source.length ? source.character(at: end) : nil
        let needsSpace = item.trailingSpace && follows != 0x20 && follows != 0x09
        return source.replacingCharacters(in: range, with: item.insertText + (needsSpace ? " " : ""))
    }

    /// `label` accepted from the engine's answer, and from the same answer narrowed at once, as the popup shows it.
    private static func accept(_ marked: String, _ label: String, options: CompletionOptions = CompletionOptions()) -> [String] {
        let (text, cursor) = split(marked)
        let engine = complete(marked, options: options)
        return [engine, engine.narrowed(in: text as NSString, cursor: cursor)].map { (result: CompletionResult?) -> String in
            guard let result, let item = result.items.first(where: { $0.label == label }) else { return "not offered" }
            return accepting(item, of: result, in: text)
        }
    }

    private static func expectBoth(_ marked: String, _ label: String, _ expected: String, options: CompletionOptions = CompletionOptions(),
                                   sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(accept(marked, label, options: options) == [expected, expected], "\(marked)", sourceLocation: sourceLocation)
    }

    // MARK: The next word

    @Test func anEmptyNameBeforeAWordLeavesTheWord() {
        Self.expectBoth("SELECT * FROM |WHERE id = 1", "orders", "SELECT * FROM orders WHERE id = 1")
        Self.expectBoth("SELECT |FROM orders", "city", "SELECT city FROM orders")
        Self.expectBoth("SELECT * FROM orders WHERE |id = 1", "city", "SELECT * FROM orders WHERE city id = 1")
        Self.expectBoth("SELECT * FROM or|ders WHERE id = 1", "orders", "SELECT * FROM orders WHERE id = 1")
        Self.expectBoth("SELECT * FROM | WHERE id = 1", "orders", "SELECT * FROM orders WHERE id = 1")
        Self.expectBoth("SELECT (|)", "ABS", "SELECT (ABS())")
    }

    @Test func narrowingBackToAnEmptyNameLeavesTheRest() throws {
        let opened = Self.complete("SELECT * FROM ord|ers")
        let empty = try #require(opened.narrowed(in: "SELECT * FROM ers" as NSString, cursor: 14))
        #expect(empty.replacementRange == 14..<14)
        #expect(Self.complete("SELECT * FROM |ers").replacementRange == 14..<14)
    }

    // MARK: Quotes

    @Test func anUnclosedQuoteEndsWithItsName() {
        Self.expectBoth("SELECT * FROM `ord| WHERE id = 1 AND `city` = 2", "orders", "SELECT * FROM `orders` WHERE id = 1 AND `city` = 2")
        Self.expectBoth("SELECT * FROM `or|d WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        Self.expectBoth("SELECT * FROM `ord|\nWHERE `city` = 2", "orders", "SELECT * FROM `orders`\nWHERE `city` = 2")
        Self.expectBoth("SELECT * FROM `ord|", "orders", "SELECT * FROM `orders`")
        Self.expectBoth("SELECT * FROM `| WHERE id = 1 AND `city` = 2", "orders", "SELECT * FROM `orders` WHERE id = 1 AND `city` = 2")
    }

    @Test func aClosedQuoteEndsWithItsQuote() {
        Self.expectBoth("SELECT * FROM `ord|ers` WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        Self.expectBoth("SELECT * FROM `ord| my old` WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        Self.expectBoth("SELECT * FROM `|` WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        Self.expectBoth("SELECT `city`, `to|tal` FROM `orders`", "total", "SELECT `city`, `total` FROM `orders`")
        Self.expectBoth("SELECT * FROM `ord|``x` WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        #expect(Self.complete("SELECT * FROM `orders`| WHERE 1").replacementRange == 14..<22)
    }

    @Test func ansiQuotesEndTheSameWay() {
        let options = CompletionOptions(lexingMode: SQLLexingMode(backslashEscapes: true, ansiQuotes: true))
        Self.expectBoth("SELECT * FROM \"ord| WHERE id = 1 AND \"city\" = 2", "orders", "SELECT * FROM `orders` WHERE id = 1 AND \"city\" = 2", options: options)
        Self.expectBoth("SELECT * FROM \"ord|ers\" WHERE \"city\" = 2", "orders", "SELECT * FROM `orders` WHERE \"city\" = 2", options: options)
    }

    // MARK: A dot that is there already

    @Test func aDatabaseBeforeItsDotAddsNone() {
        Self.expectBoth("SELECT * FROM cr|.contacts", "crm", "SELECT * FROM crm.contacts")
        Self.expectBoth("SELECT * FROM cr| .contacts", "crm", "SELECT * FROM crm .contacts")
        Self.expectBoth("CALL sh|.settle()", "shop", "CALL shop.settle()")
        Self.expectBoth("SELECT * FROM `cr|`.contacts", "crm", "SELECT * FROM `crm`.contacts")
        Self.expectBoth("RENAME TABLE orders TO cr|.x", "crm", "RENAME TABLE orders TO crm.x")
        Self.expectBoth("SELECT * FROM cr| WHERE 1", "crm", "SELECT * FROM crm. WHERE 1")
        #expect(Self.complete("SELECT * FROM cr|.contacts").items.first { $0.label == "crm" }?.continues == false)
    }

    // MARK: Invariants

    /// Names typed where a name can stand (`|`): what is typed does not change the rest of the statement. None is, or begins
    /// with, a reserved word (`SELECT set` ends the list, `to` of `total` as well).
    private static let places = [
        "SELECT | FROM orders o JOIN customers c ON c.id = o.customer_id", "SELECT id, |, total FROM orders",
        "SELECT * FROM |", "SELECT * FROM | WHERE id = 1", "SELECT * FROM orders o JOIN | ON 1",
        "SELECT * FROM orders o, |\nWHERE `city` = 'x'", "SELECT * FROM crm.|", "SELECT * FROM crm.| WHERE 1", "SELECT * FROM |.contacts",
        "SELECT * FROM orders o WHERE |", "SELECT * FROM orders o WHERE | = 1 AND `city` = 2", "SELECT * FROM orders o WHERE o.|",
        "SELECT * FROM orders o WHERE o.status = |", "SELECT * FROM orders o JOIN customers c ON |", "SELECT * FROM orders ORDER BY |",
        "SELECT city, COUNT(*) FROM orders GROUP BY |", "SELECT COUNT(|) FROM orders", "SELECT |(id) FROM orders", "UPDATE | SET x = 1",
        "UPDATE orders SET |", "UPDATE orders SET | = 1", "INSERT INTO orders (|) VALUES (1)", "CALL |", "USE |", "|",
        "WITH r AS (SELECT * FROM orders) SELECT | FROM r; SELECT 1", "RENAME TABLE orders TO |", "ALTER TABLE orders DROP COLUMN |",
    ]
    private static let typedNames = ["city", "customers", "status", "crm", "ema", "x9", "`cit", "`cust", "r"]

    private struct Answer: Equatable {
        let range: Range<Int>
        let items: [CompletionItem]

        init(_ result: CompletionResult) {
            range = result.replacementRange
            items = result.items
        }
    }

    /// Types `name` at `location` letter by letter and deletes it again; every answer narrowed from the first one, next to
    /// the engine's own.
    private static func typing(_ name: String, at location: Int, of statement: String, _ check: (String, CompletionResult, CompletionResult) -> Void) {
        let source = statement as NSString
        var opened: CompletionResult?
        for length in Array(0...name.count) + (0..<name.count).reversed() {
            let typed = String(name.prefix(length))
            let text = source.substring(to: location) + typed + source.substring(from: location)
            let cursor = location + (typed as NSString).length
            let engine = CompletionEngine.complete(text: text, cursor: cursor, schema: CompletionFixture.schema)
            if let narrowed = opened?.narrowed(in: text as NSString, cursor: cursor) {
                // Digits are a number where no name can follow: nothing is offered, so nothing is replaced.
                if !narrowed.items.isEmpty || !engine.items.isEmpty { check(text, engine, narrowed) }
            } else {
                opened = engine // the popup asks again
            }
        }
    }

    @Test func narrowingAgreesWithTheEngine() async {
        let places = Self.places
        let names = Self.typedNames
        let problems: [String] = await onDedicatedThread {
            var problems: [String] = []
            for place in places {
                let (text, cursor) = Self.split(place)
                for name in names {
                    Self.typing(name, at: cursor, of: text) { text, engine, narrowed in
                        guard Answer(engine) != Answer(narrowed) else { return }
                        problems.append("\(text): \(engine.replacementRange) \(narrowed.replacementRange) \(engine.items.prefix(2).map(\.insertText)) \(narrowed.items.prefix(2).map(\.insertText))")
                    }
                }
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.count): \(problems.prefix(8).joined(separator: "\n"))")
    }

    private static let corpus = [
        "SELECT o.city, c.name FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.total > 5 ORDER BY o.city",
        "SELECT * FROM `orders` o WHERE `city` = 'x' AND o.`total` > 1.5e3 -- note\nGROUP BY `city`",
        "UPDATE orders SET city = 'a', total = 2 WHERE id IN (SELECT id FROM customers)",
        "INSERT INTO orders (city, total) VALUES ('x', NULL) ON DUPLICATE KEY UPDATE city = 'y'",
        "SELECT * FROM crm.contacts WHERE email LIKE 'a%' AND customer_id BETWEEN 1 AND 2; SELECT 1",
    ]

    /// Anywhere, also where nobody would type a name: the range is the same.
    @Test func narrowingReplacesWhatTheEngineReplaces() async {
        let corpus = Self.corpus
        let problems: [String] = await onDedicatedThread {
            var problems: [String] = []
            for statement in corpus {
                for location in stride(from: 0, through: (statement as NSString).length, by: 3) {
                    for name in ["cit", "`ci"] {
                        Self.typing(name, at: location, of: statement) { text, engine, narrowed in
                            // A list opened for `or` in `or|ders` goes on for that name.
                            guard narrowed.replacementRange.lowerBound == engine.replacementRange.lowerBound,
                                  narrowed.replacementRange != engine.replacementRange else { return }
                            problems.append("\(text): \(engine.replacementRange) \(narrowed.replacementRange)")
                        }
                    }
                }
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.count): \(problems.prefix(8).joined(separator: "\n"))")
    }

    /// What is replaced is the name at the cursor: no blank, no operator, no more than one closing quote.
    @Test func onlyTheNameAtTheCursorIsReplaced() async {
        let corpus = Self.corpus
        let problems: [String] = await onDedicatedThread {
            var problems: [String] = []
            for statement in corpus {
                let source = statement as NSString
                for cursor in 0...source.length {
                    let result = CompletionEngine.complete(text: statement, cursor: cursor, schema: CompletionFixture.schema)
                    let range = result.replacementRange
                    guard range.lowerBound <= cursor, cursor <= range.upperBound else {
                        problems.append("\(statement) at \(cursor): \(range)")
                        continue
                    }
                    let name = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
                    let isPlain = name.utf16.allSatisfy(SQLLexer.isIdentifierPart)
                    let isQuoted = name.hasPrefix("`") && name.dropFirst().dropLast(name.count > 1 && name.hasSuffix("`") ? 1 : 0).utf16.allSatisfy(SQLLexer.isIdentifierPart)
                    if !isPlain && !isQuoted { problems.append("\(statement) at \(cursor): replaces \(name)") }
                }
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.prefix(12).joined(separator: "\n"))")
    }
}

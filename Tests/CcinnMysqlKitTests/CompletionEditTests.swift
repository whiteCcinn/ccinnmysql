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

    /// The fixture's shop, and names that only fit into quotes.
    private static let schema: SchemaSnapshot = {
        let names = CompletionFixture.shop + CompletionFixture.objects(.table, "order items", "order`s", "order.(old)")
        var columns = CompletionFixture.columns
        columns[TableKey(database: "shop", table: "order items")] = [CompletionFixture.column("unit price"), CompletionFixture.column("id")]
        return SchemaSnapshot(currentDatabase: "shop", databases: ["shop", "crm", "archive"],
                              objectsByDatabase: ["shop": names, "crm": CompletionFixture.objects(.table, "contacts", "leads")],
                              columnsByTable: columns, relationshipsByTable: CompletionFixture.byTable(CompletionFixture.relationships))
    }()

    private static func complete(_ marked: String, options: CompletionOptions = CompletionOptions()) -> CompletionResult {
        let (text, cursor) = split(marked)
        return CompletionEngine.complete(CompletionRequest(text: text, cursor: cursor), schema: schema, options: options)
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

    /// `typed` at `|`, letter by letter, as the popup follows it: narrowed while it can be, asked again when it cannot.
    private static func typing(_ typed: String, at marked: String, accept label: String, options: CompletionOptions = CompletionOptions()) -> String {
        let (statement, location) = split(marked)
        let source = statement as NSString
        var current: CompletionResult?
        var text = statement
        for length in 0...typed.count {
            let part = String(typed.prefix(length))
            text = source.substring(to: location) + part + source.substring(from: location)
            let cursor = location + (part as NSString).length
            let request = CompletionRequest(text: text, cursor: cursor)
            current = current?.narrowed(in: text as NSString, cursor: cursor) ?? CompletionEngine.complete(request, schema: schema, options: options)
        }
        guard let current, let item = current.items.first(where: { $0.label == label }) else { return "not offered" }
        return accepting(item, of: current, in: text)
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
        // The quotes pair by chance, and the lexer agrees.
        Self.expectBoth("SELECT * FROM `ord| o JOIN `customers c", "orders", "SELECT * FROM `orders` o JOIN `customers c")
        Self.expectBoth("SELECT `ci|, `total FROM orders", "city", "SELECT `city`, `total FROM orders")
        Self.expectBoth("SELECT `ci|, `total`, `x FROM orders", "city", "SELECT `city`, `total`, `x FROM orders")
    }

    /// popup's four cases.
    @Test func aQuoteTypedInFrontOfOtherTextLeavesIt() {
        #expect(Self.typing("`or", at: "SELECT * FROM |orders o JOIN `customers c", accept: "orders") == "SELECT * FROM `orders` o JOIN `customers c")
        #expect(Self.typing("`or", at: "SELECT * FROM | o JOIN `customers` c", accept: "orders") == "SELECT * FROM `orders` o JOIN `customers` c")
        #expect(Self.typing("r", at: "SELECT * FROM `o|der items` o JOIN `customers` c", accept: "order items") == "SELECT * FROM `order items` o JOIN `customers` c")
        #expect(Self.typing("`", at: "SELECT * FROM |orders o", accept: "customers") == "SELECT * FROM `customers` orders o")
        Self.expectBoth("SELECT * FROM `|orders o", "customers", "SELECT * FROM `customers` orders o")
        Self.expectBoth("SELECT * FROM `order i|tems` o WHERE a = '`'", "order items", "SELECT * FROM `order items` o WHERE a = '`'")
        #expect(Self.complete("SELECT * FROM `order i|tems` o WHERE a = '`'").replacementRange == 14..<27)
    }

    @Test func aClosedQuoteEndsWithItsQuote() {
        Self.expectBoth("SELECT * FROM `ord|ers` WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        Self.expectBoth("SELECT * FROM `|` WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        Self.expectBoth("SELECT `city`, `to|tal` FROM `orders`", "total", "SELECT `city`, `total` FROM `orders`")
        Self.expectBoth("SELECT * FROM `ord|``x` WHERE `city` = 2", "orders", "SELECT * FROM `orders` WHERE `city` = 2")
        #expect(Self.complete("SELECT * FROM `orders`| WHERE 1").replacementRange == 14..<22)
        #expect(Self.complete("SELECT * FROM `order items`| WHERE 1").replacementRange == 14..<27)
        // A stray quote elsewhere changes nothing where only letters stand in the quotes.
        Self.expectBoth("SELECT * FROM `ord|ers` WHERE `city = 2", "orders", "SELECT * FROM `orders` WHERE `city = 2")
        Self.expectBoth("SELECT * FROM `ord|` -- it`s", "orders", "SELECT * FROM `orders` -- it`s")
    }

    /// With other characters in it, a quoted name is one the position knows, or one being typed up to its closing quote.
    @Test func namesWithOtherCharactersEndWhereTheyAreKnownTo() {
        Self.expectBoth("SELECT * FROM `order| items` o", "order items", "SELECT * FROM `order items` o")
        Self.expectBoth("SELECT * FROM `or|der items` o JOIN `customers c", "order items", "SELECT * FROM `order items` o JOIN `customers c")
        Self.expectBoth("SELECT * FROM `ORDER| ITEMS` o", "order items", "SELECT * FROM `order items` o")
        Self.expectBoth("SELECT `unit| price` FROM `order items`", "unit price", "SELECT `unit price` FROM `order items`")
        Self.expectBoth("SELECT * FROM `order|``s` o", "order`s", "SELECT * FROM `order``s` o")
        Self.expectBoth("SELECT * FROM `order i|` o JOIN `customers` c", "order items", "SELECT * FROM `order items` o JOIN `customers` c")
        Self.expectBoth("SELECT * FROM `order i|` o -- it`s", "order items", "SELECT * FROM `order items` o -- it`s")
        #expect(Self.typing("order i", at: "SELECT * FROM `|` o", accept: "order items") == "SELECT * FROM `order items` o")
        #expect(Self.typing("order.(o", at: "SELECT * FROM `|` o WHERE 1", accept: "order.(old)") == "SELECT * FROM `order.(old)` o WHERE 1")
        Self.expectBoth("SELECT * FROM `order.(o|ld)` o", "order.(old)", "SELECT * FROM `order.(old)` o")
        // The editor closes the bracket; one that was not opened in the name ends it.
        Self.expectBoth("SELECT * FROM `order.(|)` o", "order.(old)", "SELECT * FROM `order.(old)` o")
        Self.expectBoth("SELECT (`ci|), `total` FROM orders", "city", "SELECT (`city`), `total` FROM orders")
        // Nothing begins so, and punctuation ends a name.
        Self.expectBoth("SELECT `x, ci|` FROM orders", "city", "SELECT `x, city` FROM orders")
        // Known nowhere: the letters at the cursor, and the rest stays.
        Self.expectBoth("SELECT * FROM `ord| my old` WHERE `city` = 2", "orders", "SELECT * FROM `orders` my old` WHERE `city` = 2")
        // `unit price` is no table.
        #expect(Self.complete("SELECT * FROM `uni|t price` o").replacementRange == 14..<19)
    }

    @Test func theRestOfTheLineIsReadInTheSessionsMode() {
        func range(_ marked: String, _ mode: SQLLexingMode) -> Range<Int> {
            let result = Self.complete(marked, options: CompletionOptions(lexingMode: mode))
            let (text, cursor) = Self.split(marked)
            let narrowed = result.narrowed(in: text as NSString, cursor: cursor)
            #expect(narrowed?.replacementRange == result.replacementRange, "\(marked)")
            return result.replacementRange
        }
        let escapes = SQLLexingMode(backslashEscapes: true, ansiQuotes: false)
        let plain = SQLLexingMode(backslashEscapes: false, ansiQuotes: false)
        // `'\\'` is a whole string without backslash escapes, so the quote after it opens a name that does not close.
        let text = "SELECT * FROM `new n|` o WHERE a = '\\' AND `x"
        #expect(range(text, escapes) == 14..<21, "in the string that goes on, the quote is text")
        #expect(range(text, plain).upperBound != 21, "the quote opens a name that never closes")
        #expect(range("SELECT * FROM `new n|` o WHERE a = '\\' AND `x` = 1", plain) == 14..<21)
    }

    @Test func ansiQuotesEndTheSameWay() {
        let options = CompletionOptions(lexingMode: SQLLexingMode(backslashEscapes: true, ansiQuotes: true))
        Self.expectBoth("SELECT * FROM \"ord| WHERE id = 1 AND \"city\" = 2", "orders", "SELECT * FROM `orders` WHERE id = 1 AND \"city\" = 2", options: options)
        Self.expectBoth("SELECT * FROM \"ord|ers\" WHERE \"city\" = 2", "orders", "SELECT * FROM `orders` WHERE \"city\" = 2", options: options)
        Self.expectBoth("SELECT * FROM \"order i|tems\" o WHERE a = '\"'", "order items", "SELECT * FROM `order items` o WHERE a = '\"'", options: options)
        Self.expectBoth("SELECT * FROM \"ord| o JOIN \"customers c", "orders", "SELECT * FROM `orders` o JOIN \"customers c", options: options)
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
            let engine = CompletionEngine.complete(text: text, cursor: cursor, schema: schema)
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

    // MARK: Random texts

    /// Lines of names, strings and comments, with quotes anywhere: closed, open and in text.
    private struct RandomTexts {
        private var generator: SeededGenerator
        private static let pieces = [
            "SELECT ", "* ", "FROM ", "WHERE ", "JOIN ", "ON ", ", ", " = ", "(", ")", ".", "\n", " ", "orders", "customers", "o", "`orders`", "`order items`",
            "`order", "items`", "`", "``", "'`'", "'it''s'", "'a`b", "'", "\"", "\"x\"", "\"`\"", "-- it`s\n", "# `x\n", "/* ` */", "/*", "`ord", "`c`",
            "1", "city", "`unit price`", "`my old", " x`", "\\", "'\\'", ";", "AS ", "`a``b`", "吉", "`é",
        ]

        init(seed: UInt64) { generator = SeededGenerator(state: seed) }

        mutating func next() -> String {
            let count = Int.random(in: 1...14, using: &generator)
            return (0..<count).map { _ in Self.pieces.randomElement(using: &generator) ?? " " }.joined()
        }

        mutating func place(in text: String) -> Int { Int.random(in: 0...(text as NSString).length, using: &generator) }
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static let modes = [SQLLexingMode(backslashEscapes: true, ansiQuotes: false), SQLLexingMode(backslashEscapes: false, ansiQuotes: false),
                                SQLLexingMode(backslashEscapes: true, ansiQuotes: true)]
    private static let knownNames: Set<String> = ["order items", "order`s", "unit price", "order.(old)"]

    /// What may be replaced: letters; a quote and letters; a quoted name of letters, one that is known, or one that is
    /// being typed up to its closing quote.
    private static func isName(_ text: String, cursorAt offset: Int) -> Bool {
        let units = Array(text.utf16)
        guard let first = units.first, first == 0x60 || first == 0x22 else { return units.allSatisfy(SQLLexer.isIdentifierPart) }
        guard units.count > 1, units.last == first else { return units.dropFirst().allSatisfy(SQLLexer.isIdentifierPart) }
        let quote = String(decoding: [first], as: UTF16.self)
        let value = String(decoding: units.dropFirst().dropLast(), as: UTF16.self)
        if value.contains("\n") || value.contains("\r") { return false }
        let name = value.replacingOccurrences(of: quote + quote, with: quote)
        // A quote that is not doubled would be another name's.
        if value.replacingOccurrences(of: quote + quote, with: "").contains(quote) { return false }
        if name.utf16.allSatisfy({ SQLLexer.isIdentifierPart($0) || $0 == first }) || knownNames.contains(name.lowercased()) { return true }
        let afterCursor = units.dropFirst(min(offset, units.count)).dropLast()
        let typed = String(decoding: units.dropLast().prefix(offset).dropFirst(), as: UTF16.self)
        let canBeTyped = !typed.contains(where: { ",();='\"<>*.".contains($0) }) || knownNames.contains { $0.hasPrefix(typed.lowercased()) }
        return afterCursor.allSatisfy { SQLLexer.isIdentifierPart($0) || $0 == first || ($0 == 0x29 && typed.contains("(")) } && canBeTyped
    }

    @Test(arguments: [1, 2, 3, 4] as [UInt64])
    func onlyANameIsReplacedInRandomTexts(seed: UInt64) async {
        let schema = Self.schema
        let problems: [String] = await onDedicatedThread {
            var texts = RandomTexts(seed: seed)
            var problems: [String] = []
            for round in 0..<1_500 {
                let text = texts.next()
                let source = text as NSString
                let cursor = texts.place(in: text)
                let mode = Self.modes[round % Self.modes.count]
                let options = CompletionOptions(lexingMode: mode)
                let result = CompletionEngine.complete(CompletionRequest(text: text, cursor: cursor, invocation: round % 2), schema: schema, options: options)
                let range = result.replacementRange
                guard range.lowerBound >= 0, range.upperBound <= source.length, range.lowerBound <= cursor, cursor <= range.upperBound else {
                    problems.append("⟦\(text)⟧ at \(cursor): \(range)")
                    continue
                }
                let replaced = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
                if !Self.isName(replaced, cursorAt: cursor - range.lowerBound) { problems.append("⟦\(text)⟧ at \(cursor): replaces ⟦\(replaced)⟧") }
                // The same answer narrowed to the same text is the same answer, or asked for again.
                if let narrowed = result.narrowed(in: source, cursor: cursor), !result.items.isEmpty || !narrowed.items.isEmpty,
                   Answer(narrowed) != Answer(result) {
                    problems.append("⟦\(text)⟧ at \(cursor): \(range) narrowed \(narrowed.replacementRange)")
                }
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.count): \(problems.prefix(12).joined(separator: "\n"))")
    }

    /// Typing goes on in a list that is open: what is replaced stays a name, whatever stands around it.
    @Test(arguments: [11, 12] as [UInt64])
    func typingInRandomTextsReplacesOnlyTheName(seed: UInt64) async {
        let schema = Self.schema
        let problems: [String] = await onDedicatedThread {
            var texts = RandomTexts(seed: seed)
            var problems: [String] = []
            for round in 0..<500 {
                let statement = texts.next()
                let source = statement as NSString
                let location = texts.place(in: statement)
                let options = CompletionOptions(lexingMode: Self.modes[round % Self.modes.count])
                let typed = ["`or", "cit", "`order i", "`"][round % 4]
                var current: CompletionResult?
                for length in 0...typed.count {
                    let part = String(typed.prefix(length))
                    let text = source.substring(to: location) + part + source.substring(from: location)
                    let cursor = location + (part as NSString).length
                    let next = current?.narrowed(in: text as NSString, cursor: cursor)
                        ?? CompletionEngine.complete(CompletionRequest(text: text, cursor: cursor), schema: schema, options: options)
                    let replaced = (text as NSString).substring(with: NSRange(location: next.replacementRange.lowerBound, length: next.replacementRange.count))
                    if !Self.isName(replaced, cursorAt: cursor - next.replacementRange.lowerBound), !next.items.isEmpty {
                        problems.append("⟦\(text)⟧ at \(cursor): replaces ⟦\(replaced)⟧")
                    }
                    current = next
                }
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.count): \(problems.prefix(12).joined(separator: "\n"))")
    }
}

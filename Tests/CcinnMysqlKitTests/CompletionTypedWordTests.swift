import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// The word at the cursor is a name being typed, whatever it spells: a reserved word typed in full must not end the query
/// around it, and gives what its own beginning gives.
@Suite("Completion of a word that is reserved")
struct CompletionTypedWordTests {
    static let words: [String] = SQLKeywords.reserved.union(SQLKeywords.reservedEverywhere).sorted().map { $0.lowercased() }

    /// Places a column can stand at; `¦` is the cursor.
    static let contexts: [String] = """
    SELECT ¦ FROM orders o
    SELECT o.id, ¦ FROM orders o JOIN customers c ON o.id = c.id WHERE c.id = 1
    SELECT ¦, o.id FROM orders o WHERE 1
    SELECT DISTINCT ¦ FROM orders o
    SELECT -¦ FROM orders o
    SELECT COUNT(¦) FROM orders o
    SELECT COUNT(DISTINCT ¦) FROM orders o
    SELECT IF(¦, 1, 2) FROM orders o
    SELECT CASE WHEN ¦ THEN 1 END FROM orders o
    SELECT CASE WHEN o.id THEN ¦ ELSE 2 END FROM orders o
    SELECT SUM(id) OVER (PARTITION BY ¦) FROM orders o
    SELECT SUM(id) OVER (ORDER BY ¦) FROM orders o
    SELECT (SELECT ¦ FROM orders o)
    SELECT * FROM (SELECT ¦ FROM orders o) d
    WITH r AS (SELECT ¦ FROM orders o) SELECT * FROM r
    SELECT 1 UNION SELECT ¦ FROM orders o
    SELECT * FROM orders o WHERE ¦
    SELECT * FROM orders o WHERE ¦ ORDER BY id
    SELECT * FROM orders o WHERE ¦ = 1 GROUP BY id
    SELECT * FROM orders o WHERE o.id = 1 AND ¦ = 1
    SELECT * FROM orders o WHERE o.id = ¦
    SELECT * FROM orders o WHERE o.id IN (¦)
    SELECT * FROM orders o WHERE o.id IN (1, ¦) AND 1
    SELECT * FROM orders o WHERE (¦) AND 1
    SELECT id FROM orders o GROUP BY ¦ LIMIT 1
    SELECT id FROM orders o GROUP BY id, ¦
    SELECT id FROM orders o HAVING ¦
    SELECT id FROM orders o ORDER BY ¦ LIMIT 1
    SELECT id FROM orders o ORDER BY id DESC, ¦
    SELECT * FROM orders o JOIN customers c ON ¦ WHERE 1
    SELECT * FROM customers c JOIN orders o ON ¦ = c.id WHERE 1
    UPDATE orders o SET ¦ = 1 WHERE id = 1
    UPDATE orders o SET id = ¦ WHERE id = 1
    UPDATE orders o SET id = 1, ¦ WHERE id = 1
    INSERT INTO orders (¦)
    INSERT INTO orders (¦) VALUES (1)
    INSERT INTO orders (id, ¦) VALUES (1)
    INSERT INTO orders (id) VALUES (1) ON DUPLICATE KEY UPDATE ¦ = 1
    INSERT INTO customers (id) SELECT ¦ FROM orders o ON DUPLICATE KEY UPDATE id = 1
    DELETE FROM orders WHERE ¦ LIMIT 1
    SELECT * FROM orders o WHERE o.¦ = 1
    SELECT o.¦, 1 FROM orders o
    """.components(separatedBy: "\n")

    private static let schema: SchemaSnapshot = {
        func column(_ name: String, _ ordinal: Int) -> ColumnInfo {
            ColumnInfo(name: name, ordinal: ordinal, dataType: "int", columnType: "int", isNullable: true)
        }
        let orders: [ColumnInfo] = (["id"] + words.map { $0 + "_x" }).enumerated().map { column($1, $0 + 1) }
        // No query names this one: its columns are those of no table in scope.
        let stray: [ColumnInfo] = words.enumerated().map { column($1 + "_stray", $0 + 1) }
        return SchemaSnapshot(currentDatabase: "shop", databases: ["shop"],
                              objectsByDatabase: ["shop": ["orders", "customers", "stray"].map { .init(name: $0, kind: .table) }],
                              columnsByTable: [TableKey(database: "shop", table: "orders"): orders, TableKey(database: "shop", table: "stray"): stray,
                                               TableKey(database: "shop", table: "customers"): [column("id", 1)]])
    }()

    @Test func theOutlineIsThatOfAnyOtherName() {
        var problems: [String] = []
        for context in Self.contexts {
            for word in Self.words {
                let neutral = String(repeating: "q", count: word.utf16.count)
                let found = Self.sketch(context, typing: word)
                let expected = Self.sketch(context, typing: neutral).map { $0.replacingOccurrences(of: neutral, with: word) }
                if found != expected { problems.append("\(context) \(word): \(found) instead of \(expected)") }
            }
        }
        #expect(problems.isEmpty, "\(problems.count): \(problems.prefix(5))")
    }

    @Test(arguments: contexts)
    func theColumnsAreThoseOfItsBeginning(context: String) {
        var missing: [String] = []
        for word in Self.words {
            let cursor = (context as NSString).range(of: "¦").location
            let text = context.replacingOccurrences(of: "¦", with: word)
            let result = CompletionEngine.complete(text: text, cursor: cursor + word.utf16.count, schema: Self.schema)
            let labels = Set(result.items.map(\.label))
            if !labels.contains(word + "_x") || labels.contains(word + "_stray") { missing.append(word) }
        }
        #expect(missing.isEmpty, "\(context): \(missing)")
    }

    /// The quote before it is not closed yet.
    @Test(arguments: ["SELECT `¦ FROM orders o", "SELECT o.id, `¦ FROM orders o WHERE 1", "SELECT * FROM orders o WHERE `¦", "SELECT id FROM orders o ORDER BY `¦"])
    func theColumnsAreThoseOfItsBeginningBehindAnOpenQuote(context: String) {
        theColumnsAreThoseOfItsBeginning(context: context)
    }

    /// A keyword the cursor stands before is none being typed.
    @Test func aKeywordAfterTheCursorStaysOne() {
        #expect(Self.sketch("SELECT ¦FROM orders o", typing: "") == ["select orders o ->"])
        let lexer = SQLLexer("SELECT FROM orders o")
        let tokens = SQLOutlineTests.significantTokens(of: lexer)
        #expect(SQLOutline.parse(tokens: tokens, lexer: lexer, typedName: 7..<7).blocks.first?.sources.count == 1)
        #expect(SQLOutline.parse(tokens: tokens, lexer: lexer, typedName: 7..<11).blocks.first?.sources.isEmpty == true)
    }

    private static func sketch(_ context: String, typing word: String) -> [String] {
        let cursor = (context as NSString).range(of: "¦").location
        let lexer = SQLLexer(context.replacingOccurrences(of: "¦", with: word))
        let tokens = SQLOutlineTests.significantTokens(of: lexer)
        let name = cursor..<(cursor + word.utf16.count)
        return SQLOutlineTests.sketch(of: SQLOutline.parse(tokens: tokens, lexer: lexer, typedName: name))
    }
}

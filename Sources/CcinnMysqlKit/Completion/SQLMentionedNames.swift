import Foundation

/// The names a SQL text may use as databases and tables, found by lexing only. Over-approximates: a column becomes a
/// "table" and an alias a "database"; callers look the names up in what the server lists.
public struct SQLMentionedNames: Sendable, Equatable {
    /// As written (case kept); match them case-insensitively. Includes the current database.
    public private(set) var databases: Set<String>
    public private(set) var tables: Set<TableKey>

    /// Reads at most the first `maxLength` UTF-16 units of `sql`.
    public init(sql: String, currentDatabase: String?, mode: SQLLexingMode = .standard, maxLength: Int = .max) {
        let text = maxLength == .max ? sql : String(decoding: sql.utf16.prefix(max(0, maxLength)), as: UTF16.self)
        let lexer = SQLLexer(text, mode: mode)
        self.init(tokens: lexer.tokens().filter { $0.kind != .comment }, lexer: lexer, currentDatabase: currentDatabase)
    }

    /// From a text's tokens without its comments.
    init(tokens: [SQLToken], lexer: SQLLexer, currentDatabase: String?) {
        let current = currentDatabase.flatMap { $0.isEmpty ? nil : $0 }
        databases = []
        tables = []
        if let current { databases.insert(current) }
        var index = 0
        while index < tokens.count {
            guard Self.isName(tokens[index], lexer) else {
                index += 1
                continue
            }
            var parts = [lexer.identifierValue(of: tokens[index])]
            index += 1
            // `crm.` at the cursor names a database before it names a table.
            if index < tokens.count, Self.isDot(tokens[index], lexer) { databases.insert(parts[0]) }
            while index + 1 < tokens.count, Self.isDot(tokens[index], lexer), Self.isNameAfterDot(tokens[index + 1]) {
                parts.append(lexer.identifierValue(of: tokens[index + 1]))
                index += 2
            }
            if parts.count >= 2 {
                insert(database: parts[parts.count - 2], table: parts[parts.count - 1])
                // `shop.orders.id` also names the table `shop.orders`.
                if parts.count >= 3 { insert(database: parts[parts.count - 3], table: parts[parts.count - 2]) }
            } else if let current {
                tables.insert(TableKey(database: current, table: parts[0]))
            }
        }
    }

    private mutating func insert(database: String, table: String) {
        databases.insert(database)
        tables.insert(TableKey(database: database, table: table))
    }

    static func isName(_ token: SQLToken, _ lexer: SQLLexer) -> Bool {
        switch token.kind {
        case .identifier, .quotedIdentifier: true
        case .keyword: !SQLKeywords.reserved.contains(lexer.text(of: token).uppercased())
        default: false
        }
    }

    /// A reserved word is a name right after a dot: `shop.order`.
    private static func isNameAfterDot(_ token: SQLToken) -> Bool {
        token.kind == .identifier || token.kind == .quotedIdentifier || token.kind == .keyword
    }

    private static func isDot(_ token: SQLToken, _ lexer: SQLLexer) -> Bool {
        token.kind == .punctuation && lexer.units[token.range.lowerBound] == 0x2E
    }
}

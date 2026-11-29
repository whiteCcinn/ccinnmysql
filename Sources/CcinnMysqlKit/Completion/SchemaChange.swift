import Foundation

/// What a DDL statement may have changed, for the completion schema cache: every database it names (and the current
/// one), and every name it uses as a table. Over-approximates: a column name becomes a "table" that is not cached, and
/// `t.c` names a "database" `t` that the caller does not know; dropping or reloading those costs nothing.
public struct SchemaChange: Sendable, Equatable {
    /// As written in the statement (case kept); match them case-insensitively.
    public let databases: Set<String>
    public let tables: Set<TableKey>
    /// `CREATE`/`DROP DATABASE` (or `SCHEMA`, or `CREATE OR REPLACE`): the list of databases changed.
    public let changesDatabaseList: Bool
    /// `DROP DATABASE`, `CREATE OR REPLACE DATABASE`: the database that is gone, with its tables.
    public let droppedDatabase: String?

    /// `mode`: how the session that ran `sql` lexes it.
    public init(sql: String, currentDatabase: String?, mode: SQLLexingMode = .standard) {
        let lexer = SQLLexer(sql, mode: mode)
        let tokens = lexer.tokens().filter { $0.kind != .comment }
        let database = DatabaseStatement(tokens: tokens, lexer: lexer)
        changesDatabaseList = database.map { $0.verb != .alter } ?? false
        droppedDatabase = database?.verb == .drop || database?.verb == .replace ? database?.name : nil
        let mentioned = SQLMentionedNames(tokens: tokens, lexer: lexer, currentDatabase: currentDatabase)
        databases = mentioned.databases.union([database?.name].compactMap { $0 })
        tables = mentioned.tables
    }
}

/// `CREATE` (`OR REPLACE`, MariaDB), `ALTER` or `DROP` `DATABASE` (`SCHEMA`), and the database it names, if it does.
private struct DatabaseStatement {
    enum Verb { case create, replace, alter, drop }

    let verb: Verb
    let name: String?

    /// From a statement's tokens without its comments; `nil` for any other statement.
    init?(tokens: [SQLToken], lexer: SQLLexer) {
        func word(_ index: Int) -> String {
            guard index < tokens.count, tokens[index].kind == .keyword || tokens[index].kind == .identifier else { return "" }
            return lexer.text(of: tokens[index]).uppercased()
        }
        var index = 1
        switch word(0) {
        case "CREATE" where word(1) == "OR" && word(2) == "REPLACE":
            verb = .replace
            index = 3
        case "CREATE": verb = .create
        case "ALTER": verb = .alter
        case "DROP": verb = .drop
        default: return nil
        }
        guard ["DATABASE", "SCHEMA"].contains(word(index)) else { return nil }
        index += 1
        if word(index) == "IF" {
            index += 1
            while ["NOT", "EXISTS"].contains(word(index)) { index += 1 }
        }
        name = index < tokens.count && SQLMentionedNames.isName(tokens[index], lexer) ? lexer.identifierValue(of: tokens[index]) : nil
    }
}

/// How long completion trusts cached schema, and how long it leaves a failed load alone.
public enum SchemaCachePolicy {
    /// Object lists and columns older than this are reloaded in the background (tables created by migrations or
    /// other clients appear without a manual refresh).
    public static let maxAge: TimeInterval = 300
    /// A database whose object list failed to load (no privilege, gone) is not asked again on every key.
    public static let failureBackoff: TimeInterval = 60
    /// After a lost connection, which says nothing about what was asked: one attempt this often while something is
    /// needed and the server cannot be reached.
    public static let connectionBackoff: TimeInterval = 5

    public static func isStale(loadedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(loadedAt) > maxAge
    }

    public static func mayRetry(_ failure: SchemaLoadFailure?, now: Date) -> Bool {
        guard let failure else { return true }
        return now.timeIntervalSince(failure.at) > (failure.reason == .connection ? connectionBackoff : failureBackoff)
    }

    public static func mayRetry(failedAt: Date?, now: Date) -> Bool {
        guard let failedAt else { return true }
        return now.timeIntervalSince(failedAt) > failureBackoff
    }
}

/// Why something could not be loaded, and when.
public struct SchemaLoadFailure: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// The server said no, did not find it, or took too long.
        case refused
        /// The server could not be reached.
        case connection
    }

    public let reason: Reason
    public let at: Date

    public init(_ reason: Reason, at date: Date) {
        self.reason = reason
        at = date
    }
}

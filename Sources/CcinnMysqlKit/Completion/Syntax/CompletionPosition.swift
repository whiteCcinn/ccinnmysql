import Foundation

/// What the grammar allows at the cursor: which names, and which keywords. Finding it is syntax only; which tables and
/// columns exist is the candidates' business.
struct CompletionPosition: Sendable, Equatable {
    enum Clause: Sendable, Equatable {
        case select, from, on, using, `where`, groupBy, having, window, orderBy, limit, set, values, returning, call, other
    }

    /// An expression's operand may start here: a column, a function, a literal, a subquery, ….
    struct Operand: Sendable, Equatable {
        var clause: Clause
        /// The first operand of its clause or list item (right after ON, WHERE, AND, BY, a comma, …): a predicate, a
        /// sort key or an output starts here.
        var startsItem: Bool
        /// The column on the other side of a comparison (`o.status = |`, `o.id IN (|`), as written.
        var comparedWith: [String]?
        /// The comparison is `=`, `<=>`, `<>` or `!=` (or `IN`).
        var isEquality = false
        /// The call whose arguments the cursor is in, upper-cased (`COUNT`, `IF`).
        var call: String?
        /// Columns the list already names (GROUP BY, ORDER BY, the SELECT list), as written.
        var listed: [[String]] = []
        /// The key sorts the rows of a UNION, so only the names of `block`'s outputs can be used, not its sources' columns.
        var ordersSetOperation = false
    }

    enum TableRole: Sendable, Equatable {
        /// `FROM |`, `FROM a, |`.
        case from
        /// `JOIN |`.
        case join
        /// `UPDATE |`, `INSERT INTO |`, `TRUNCATE |`, `ALTER TABLE |`, `DESCRIBE |`, …: an existing base table.
        case target
        /// `DROP VIEW |`, `SHOW CREATE VIEW |`.
        case view
    }

    enum ColumnRole: Sendable, Equatable {
        /// `INSERT INTO t (a, |`.
        case insertColumn
        /// `UPDATE t SET a = 1, |`, `ON DUPLICATE KEY UPDATE |`.
        case setTarget
        /// `JOIN b USING (|`.
        case using
        /// `ALTER TABLE t DROP COLUMN |`, `CREATE INDEX i ON t (|`: a column of `table`.
        case ddl(table: [String])
    }

    enum Slot: Sendable, Equatable {
        /// Nothing can be suggested: a new name, a number, the inside of a string or comment.
        case nothing
        /// Only `keywords`.
        case keywords
        case statementStart
        /// After a leading `EXPLAIN`/`DESC`/`DESCRIBE`: a table, or the statement to explain (in `keywords`).
        case explainTarget
        case table(TableRole)
        case database
        /// `CALL |`.
        case procedure
        /// Right after a table reference without an alias: an alias may follow, and `keywords`.
        case tableAlias(path: [String])
        case operand(Operand)
        /// `ON |` of a join: whole conditions, and operands.
        case joinCondition(Operand)
        /// Only a column can stand here.
        case column(ColumnRole, listed: [String])
        /// `FORCE INDEX (|`, `DROP INDEX |`, of `table`.
        case index(table: [String])
        /// After a dot. `path` is what stands before it, unquoted.
        case member(path: [String], of: Member)
        case dataType
        case characterSet
        case collation
        case engine
        /// `INTERVAL 1 |`, `EXTRACT(|`, `TIMESTAMPDIFF(|`.
        case intervalUnit
        /// `OVER |`, `WINDOW` references: names of the block's windows.
        case window
    }

    /// What a dotted name at the cursor can name.
    enum Member: Sendable, Equatable {
        /// A column (`o.|`, `db.t.|`), or a table (`db.|`) on the way to one.
        case column
        /// A table of the database before the dot.
        case table(TableRole)
        case procedure
    }

    /// The innermost block containing the cursor (index into `SQLOutline.blocks`).
    var block: Int
    var slot: Slot
    /// The keywords (or phrases: `GROUP BY`) the grammar allows here, the likeliest first, upper-cased.
    var keywords: [String]
    /// A name that does not exist yet goes here (`RENAME TABLE a TO |`): what `slot` lists can only qualify it.
    var isNewName = false

    static let nothing = CompletionPosition(block: 0, slot: .nothing, keywords: [])

    /// What may stand at `cursor` (the UTF-16 offset where the name being completed starts), from the statement's
    /// significant tokens (the name at the cursor included, if any) and their outline.
    static func locate(tokens: [SQLToken], lexer: SQLLexer, cursor: Int, outline: SQLOutline) -> CompletionPosition {
        .nothing
    }
}

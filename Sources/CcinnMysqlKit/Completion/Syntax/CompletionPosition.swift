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
        /// sort key or an output starts here. Not in the arguments of a call, nor among the values of IN.
        var startsItem: Bool
        /// The column on the other side of a comparison (`o.status = |`, `o.id IN (|`, `CASE o.status WHEN |`), or the one
        /// written to (`SET status = |`, the column listed at this place of `VALUES (|`), as written.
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
        /// `ALTER TABLE |`, `TRUNCATE |`, `REFERENCES |`: a table, and no view.
        case base
        /// `DROP VIEW |`, `SHOW CREATE VIEW |`.
        case view
        /// `FOR UPDATE OF |`, `DELETE | FROM …`: a source of the block, by its alias or name.
        case source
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
        /// The types are in `keywords`.
        case dataType
        /// The names are `CompletionKeywords.characterSets`; `keywords` may add DEFAULT.
        case characterSet
        /// The names are `CompletionKeywords.collations`.
        case collation
        /// The names are `CompletionKeywords.engines`.
        case engine
        /// `INTERVAL 1 |`, `EXTRACT(|`, `TIMESTAMPDIFF(|`. The units are in `keywords`.
        case intervalUnit
        /// `OVER |`, `OVER (|`: names of the block's windows, and `keywords`.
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
        let cursor = max(0, min(cursor, lexer.units.count))
        let block = outline.innermostBlock(at: cursor)
        let after = tokens.partitioningIndex { $0.range.upperBound > cursor }
        let isInsideToken = after < tokens.count && tokens[after].range.lowerBound < cursor
        guard !isInsideToken else { return CompletionPosition(block: block, slot: .nothing, keywords: []) }
        var reader = SyntaxReader(SyntaxTokens(tokens, lexer: lexer, endingBy: cursor))
        reader.readStatements()
        guard let found = reader.found else { return CompletionPosition(block: block, slot: .nothing, keywords: []) }
        var position = CompletionPosition(block: block, slot: found.slot, keywords: found.keywords.uniqued(), isNewName: found.isNewName)
        if let other = found.block, outline.blocks.indices.contains(other) { position.block = other }
        position.addWhatFollows(tokens: tokens[after...], lexer: lexer, cursor: cursor, outline: outline)
        return position
    }

    /// Completes the slot with what is written after the cursor: the rest of its list, the table of a DROP INDEX.
    private mutating func addWhatFollows(tokens: ArraySlice<SQLToken>, lexer: SQLLexer, cursor: Int, outline: SQLOutline) {
        switch slot {
        case let .operand(operand):
            slot = .operand(completed(operand, tokens: tokens, lexer: lexer, cursor: cursor, outline: outline))
        case let .joinCondition(operand):
            slot = .joinCondition(completed(operand, tokens: tokens, lexer: lexer, cursor: cursor, outline: outline))
        case let .column(role, listed):
            let following: [String] = Self.namesAfter(cursor, tokens, lexer, outline).compactMap(\.last)
            slot = .column(role, listed: listed + following)
        case .index(table: []):
            guard outline.blocks.indices.contains(block), case let .table(path)? = outline.blocks[block].sources.first?.kind else {
                slot = keywords.isEmpty ? .nothing : .keywords
                return
            }
            slot = .index(table: path)
        default:
            break
        }
    }

    private func completed(_ operand: Operand, tokens: ArraySlice<SQLToken>, lexer: SQLLexer, cursor: Int, outline: SQLOutline) -> Operand {
        guard operand.startsItem, operand.call == nil else { return operand }
        var operand = operand
        switch operand.clause {
        case .select:
            guard outline.blocks.indices.contains(block) else { break }
            for output in outline.blocks[block].outputs where output.range.upperBound < cursor || output.range.lowerBound > cursor {
                if case let .column(path) = output.value { operand.listed.append(path) }
            }
        case .groupBy, .orderBy:
            operand.listed += Self.namesAfter(cursor, tokens, lexer, outline)
        default:
            break
        }
        return operand
    }

    /// The names of the list the cursor is in that are written after it: items that are a name, or start with one that is
    /// assigned to or sorted by. The name at the cursor is left out.
    private static func namesAfter(_ cursor: Int, _ tokens: ArraySlice<SQLToken>, _ lexer: SQLLexer, _ outline: SQLOutline) -> [[String]] {
        let source = SyntaxTokens(Array(tokens), lexer: lexer, typedName: outline.typedName)
        var reader = SyntaxReader(source)
        var names: [[String]] = []
        if source.start(of: 0) == cursor, reader.isName { _ = reader.readPath(of: .column) }
        while !reader.atEnd {
            if reader.isName {
                let path = reader.readPath(of: .column)
                let isItem = reader.atEnd || CompletionKeywords.afterListedName.contains(reader.word) || reader.endsParentheses
                if path.isComplete, isItem { names.append(path.parts) }
            }
            while !reader.atEnd, reader.word != ",", reader.word != ")", !reader.endsParentheses { reader.skipAnything() }
            guard reader.accept(",") else { break }
        }
        return names
    }
}

private extension Array where Element: Hashable {
    /// Each element once, where it stands first.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

private extension Array {
    /// The index of the first element that meets `predicate`, which every element after it meets too.
    func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

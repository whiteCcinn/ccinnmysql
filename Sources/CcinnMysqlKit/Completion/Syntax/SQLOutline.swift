import Foundation

/// The structure of one statement as far as completion needs it: its query blocks, what each reads, and what each
/// returns. Built from tokens, tolerant of unfinished SQL: whatever is missing is simply absent. All ranges are UTF-16
/// offsets of the lexed text; block indices refer to `blocks`.
struct SQLOutline: Sendable, Equatable {
    /// Why a block is nested, which decides the names it sees.
    enum Nesting: Sendable, Equatable {
        /// The statement itself. There are several when a `;` is missing, and in the body of a routine.
        case statement
        /// A subquery in an expression, or the query of `EXISTS`/`IN`: sees the enclosing block's sources. So does the
        /// body of a trigger, whose definition has the sources NEW and OLD.
        case subquery
        /// `FROM ( … ) d`, and the query of INSERT … SELECT or CREATE … AS: does not see the enclosing block's sources.
        case derivedTable
        /// `LATERAL ( … ) d`: sees the sources before it.
        case lateral
        /// The body of a `WITH` table: does not see the enclosing block's sources.
        case commonTable
        /// A later branch of `UNION`/`EXCEPT`/`INTERSECT`; `first` is the index of the first branch, whose nesting,
        /// parent and common tables also apply here, and whose outputs name the result.
        case setOperationBranch(first: Int)
    }

    enum Verb: Sendable, Equatable {
        case select, insert, replace, update, delete, ddl, other
    }

    /// `WITH name [(columns)] AS (body)`, or `name` still without a body.
    struct CommonTable: Sendable, Equatable {
        var name: String
        var columns: [String]?
        var body: Int?
        /// Where the definition ends; a common table is visible to the definitions after it and to the main query.
        var range: Range<Int>
        var isRecursive: Bool
    }

    /// One table, derived table or table function of a FROM list, an UPDATE, an INTO, ….
    struct Source: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            /// `[database.]table`, unquoted values.
            case table(path: [String])
            /// `( SELECT … )`; `nil` while the parentheses hold no query yet.
            case derived(block: Int?)
            /// `JSON_TABLE(…)` and the like, with the columns it declares.
            case function(name: String, columns: [String])
        }

        var kind: Kind
        var alias: String?
        /// `AS t (a, b)`.
        var columnAliases: [String]?
        /// From the table's first token to its alias.
        var range: Range<Int>
        /// Introduced by some JOIN (not by FROM or a comma).
        var isJoined: Bool

        /// The name columns are qualified with.
        var qualifier: String? {
            if let alias { return alias }
            if case let .table(path) = kind { return path.last }
            return nil
        }
    }

    /// One item of a SELECT list.
    struct Output: Sendable, Equatable {
        enum Value: Sendable, Equatable {
            /// `*` or `t.*`.
            case star(qualifier: [String])
            /// `[[db.]t.]column`.
            case column(path: [String])
            case expression(hasAggregate: Bool)
        }

        var value: Value
        var alias: String?
        var range: Range<Int>

        /// The result column's name, when it has one.
        var name: String? {
            if let alias { return alias }
            if case let .column(path) = value { return path.last }
            return nil
        }
    }

    struct Block: Sendable, Equatable {
        var verb: Verb
        var range: Range<Int>
        var parent: Int?
        var nesting: Nesting
        var commonTables: [CommonTable] = []
        var sources: [Source] = []
        var outputs: [Output] = []
        /// `INSERT INTO t (a, b)`: the columns listed.
        var insertColumns: [String]?
        /// `WINDOW w AS (…)` names.
        var windows: [String] = []
        /// `CREATE TABLE t (a INT, …)`: the columns defined, for the names its own keys and checks may use.
        var definedColumns: [String] = []
    }

    /// Document order, every block after the blocks that enclose it. Never empty.
    var blocks: [Block]
    /// The name being typed: the token there is one, whatever it spells.
    var typedName: Range<Int>?

    /// The outline of one statement's significant tokens (no comments, no `;`). Linear; never traps. `typedName` is where the
    /// name at the cursor stands, empty or `nil` when there is none: a word that is being typed starts no clause.
    static func parse(tokens: [SQLToken], lexer: SQLLexer, typedName: Range<Int>? = nil) -> SQLOutline {
        var reader = SyntaxReader(SyntaxTokens(tokens, lexer: lexer, typedName: typedName))
        reader.readStatements()
        return SQLOutline(blocks: reader.blocks, typedName: typedName)
    }

    /// The innermost block around `offset`: a block starts after its first token's start, the statement's holds everything.
    func innermostBlock(at offset: Int) -> Int {
        let inner = blocks.indices.last { (index: Int) -> Bool in
            let range = blocks[index].range
            return index > 0 && range.lowerBound < offset && offset <= range.upperBound
        }
        return inner ?? 0
    }
}

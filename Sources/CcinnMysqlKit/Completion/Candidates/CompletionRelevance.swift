/// How well a candidate fits its position, whatever was typed: higher first among equal matches.
enum CompletionRelevance {
    /// A whole join condition after `ON`, every column of a list.
    static let wholeClause = 1_000
    /// A value the compared column can have.
    static let value = 900
    static let relatedColumn = 800
    static let sameNameColumn = 760
    static let sameTypeColumn = 700
    /// `customers c ON c.id = o.customer_id`, from a declared or confirmed relationship; less when the table is joined already.
    static let trustedJoin = 760
    static let repeatedJoin = 720
    static let trustedTable = 690
    /// A table that joins according to its names or an unconfirmed relationship, and that join itself.
    static let inferredTable = 650
    static let inferredJoin = 560
    /// A column of the SELECT list, in GROUP BY; an alias of it in ORDER BY.
    static let groupedOutput = 680
    static let outputAlias = 640
    /// The keyword that starts the likeliest continuation (`IN (` → SELECT).
    static let likelyKeyword = 600
    /// The table being joined, in its ON.
    static let joinedColumn = 560
    static let commonTable = 540
    static let column = 500
    static let table = 500
    static let outerColumn = 400
    /// A column of a table that is not in the statement (yet).
    static let unscopedColumn = 350
    static let qualifier = 300
    static let database = 300
    static let aggregate = 230
    static let function = 220
    static let windowFunction = 210
    static let storedFunction = 200
    static let qualifiedTable = 200
    /// 100–199, by how likely the keyword is.
    static let keyword = 100
    /// Offered only because everything was asked for.
    static let widened = 50
    /// Grammatical, hardly ever meant (a column in VALUES).
    static let unlikely = 40
}

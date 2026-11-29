import Foundation

/// Whether a `;` ends a statement or stands in the body of a routine, trigger or event. Follows the words of one statement:
/// what opens and closes statements inside others, and the CASE expressions, which END closes too.
struct RoutineBody {
    private enum Header { case start, definition, routine, other }
    private enum Open { case statement, expression }

    private var header = Header.start
    private var open: [Open] = []
    /// A statement can start with the next word.
    private var startsStatement = false
    private var last = ""

    /// A `;` here ends no statement.
    var isOpen: Bool { !open.isEmpty }

    /// Follows the next token of the statement: `word` is a keyword or name in upper case, a punctuation mark, or empty.
    mutating func read(_ word: String) {
        defer { last = word }
        switch header {
        case .start:
            header = word == "CREATE" || word == "ALTER" ? .definition : .other
        case .definition:
            if Self.routines.contains(word), last != "=", last != "." { header = .routine }
            if Self.otherObjects.contains(word) { header = .other }
        case .routine:
            readBody(word)
        case .other:
            break
        }
    }

    private mutating func readBody(_ word: String) {
        let starts = startsStatement
        startsStatement = false
        if last == "." { return }
        switch word {
        case "BEGIN":
            open.append(.statement)
            startsStatement = true
        case "IF", "WHILE", "LOOP", "REPEAT":
            guard starts else { return }
            open.append(.statement)
            startsStatement = word == "LOOP" || word == "REPEAT"
        case "CASE":
            if last != "END" { open.append(starts ? .statement : .expression) }
        case "END":
            _ = open.popLast()
        case ";", "DO", "ROW", ":":
            startsStatement = true
        case "THEN", "ELSE":
            startsStatement = open.last == .statement
        default:
            // `FOR EACH ROW FOLLOWS other |`
            startsStatement = last == "FOLLOWS" || last == "PRECEDES"
        }
    }

    private static let routines: Set<String> = ["EVENT", "FUNCTION", "PROCEDURE", "TRIGGER"]
    private static let otherObjects: Set<String> = CompletionKeywords.words("""
    DATABASE INDEX ROLE SCHEMA SEQUENCE SERVER TABLE TABLESPACE USER VIEW
    """)
}

extension SQLOutline {
    /// The tokens of the statement around `cursor`, without the `;` after it; a routine's body is one statement.
    static func statementTokens(_ tokens: [SQLToken], around cursor: Int, lexer: SQLLexer) -> ArraySlice<SQLToken> {
        var start = 0
        var body = RoutineBody()
        for (index, token) in tokens.enumerated() where token.kind != .comment {
            let word = SyntaxTokens.word(of: token, lexer)
            guard word == ";", !body.isOpen else {
                body.read(word)
                continue
            }
            if token.range.lowerBound >= cursor { return tokens[start..<index] }
            start = index + 1
            body = RoutineBody()
        }
        return tokens[start...]
    }
}

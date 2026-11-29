import Foundation

/// How completed keywords go in.
enum KeywordItems {
    /// Where a keyword stands, as far as what follows it depends on that.
    enum Place: Sendable {
        case statementStart
        /// A value may stand here (`DEFAULT`).
        case operand
        case other
    }

    /// Phrases that end with these lead straight to a name: its list shows at once.
    private static let continuingWords: Set<String> = words("""
    AND BY CALL DESCRIBE EXPLAIN FROM HAVING INTO JOIN ON OR SELECT SET STRAIGHT_JOIN TABLE TABLES UPDATE USE WHERE COLUMN VIEW
    """)
    /// … unless they are these, after which nothing has to come.
    private static let closedPhrases: Set<String> = phrases("""
    FOR UPDATE|FOR SHARE|UNLOCK TABLES|LOCK IN SHARE MODE|SKIP LOCKED|WITH ROLLUP|CURRENT ROW|UNBOUNDED PRECEDING|UNBOUNDED FOLLOWING|\
    PRECEDING|FOLLOWING|FULL TABLES|OPEN TABLES|START TRANSACTION|COMMIT|ROLLBACK|BEGIN|READ ONLY|READ WRITE|DETERMINISTIC|\
    AUTO_INCREMENT|UNSIGNED|ZEROFILL|VISIBLE|INVISIBLE|STORED|VIRTUAL|CASCADE|RESTRICT|NO ACTION|SET NULL|SET DEFAULT|FIRST|\
    DATABASES|SCHEMAS|PROCESSLIST|FULL PROCESSLIST|WARNINGS|ERRORS|ENGINES|STORAGE ENGINES|PLUGINS|PRIVILEGES|PROFILES|GRANTS|\
    ENGINE INNODB STATUS|MASTER STATUS|REPLICA STATUS|SLAVE STATUS|BINARY LOG STATUS|BINARY LOGS|REPLICAS|READ|WRITE|READ LOCAL|\
    LOW_PRIORITY WRITE|OFF|FOR EACH ROW|ON UPDATE CURRENT_TIMESTAMP|DEFAULT CURRENT_TIMESTAMP|WITH GRANT OPTION|WITH CHECK OPTION
    """)
    /// Phrases that end with these are complete: a comma, a parenthesis or nothing may follow.
    private static let closingWords: Set<String> = words("""
    ASC CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER DESC END FALSE LOCALTIME LOCALTIMESTAMP MAXVALUE NOWAIT NULL TRUE \
    UNKNOWN UTC_DATE UTC_TIME UTC_TIMESTAMP
    """)

    static func item(_ phrase: String, relevance: Int, place: Place) -> CompletionItem {
        let last = phrase.split(separator: " ").last.map(String.init) ?? phrase
        // Leading a statement DESC is DESCRIBE; after a sort key it ends it.
        let describes = place == .statementStart && phrase == "DESC"
        let isClosed = !describes && (closedPhrases.contains(phrase) || closingWords.contains(last) || (place == .operand && phrase == "DEFAULT"))
        return CompletionItem(kind: .keyword, label: phrase, insertText: phrase, detail: nil, relevance: relevance,
                              continues: !isClosed && (describes || continuingWords.contains(last)), trailingSpace: !isClosed)
    }

    private static func words(_ text: String) -> Set<String> { Set(text.split(whereSeparator: \.isWhitespace).map(String.init)) }

    private static func phrases(_ text: String) -> Set<String> {
        Set(text.split(separator: "|").map { (phrase: Substring) -> String in phrase.trimmingCharacters(in: .whitespacesAndNewlines) })
    }
}

/// The built-in functions, prepared once.
enum FunctionItems {
    static let aggregates = segment { $0.category == .aggregate }
    static let windows = segment { $0.category == .window }
    static let others = segment { $0.category != .aggregate && $0.category != .window && !tableFunctions.contains($0.name) }
    /// They stand where a table does.
    static let tables = segment { tableFunctions.contains($0.name) }
    private static let tableFunctions: Set<String> = ["JSON_TABLE"]

    private static func segment(_ isIncluded: (SQLFunction) -> Bool) -> CompletionSegment {
        CompletionSegment(named: SQLFunctions.all.filter(isIncluded).map { (function: SQLFunction) -> CompletionItem in
            call(of: CompletionItem(kind: .function, label: function.name, insertText: function.name, detail: function.signature,
                                    documentation: function.summary),
                 takesArguments: takesArguments(function))
        })
    }

    /// `NOW([fsp])`, `CURDATE()`: usually called without any.
    static func takesArguments(_ function: SQLFunction) -> Bool {
        guard let open = function.signature.firstIndex(of: "(") else { return true }
        var depth = 0
        for character in function.signature[open...].dropFirst() {
            if character == "[" { depth += 1 }
            if character == "]" { depth -= 1 }
            if character == ")", depth == 0 { return false }
            // Anything outside the brackets is an argument.
            if depth == 0, character != "]", !character.isWhitespace { return true }
        }
        return true
    }

    /// The name with its parentheses, the caret between them if something goes there.
    static func call(of item: CompletionItem, takesArguments: Bool) -> CompletionItem {
        item.with(insertText: item.insertText + "()", caretOffset: takesArguments ? item.insertText.utf16.count + 1 : nil)
    }

    /// Without the parentheses: the name's own follow.
    static func name(of item: CompletionItem) -> CompletionItem {
        CompletionItem(kind: item.kind, label: item.label,
                       insertText: item.insertText.hasSuffix("()") ? String(item.insertText.dropLast(2)) : item.insertText,
                       detail: item.detail, documentation: item.documentation, relevance: item.relevance)
    }
}

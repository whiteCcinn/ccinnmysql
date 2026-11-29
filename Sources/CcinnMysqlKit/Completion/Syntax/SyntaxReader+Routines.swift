import Foundation

/// The statements of stored routines. What encloses others ends before them: each is read as a statement of its own, and
/// `openStatements` holds what is still open.
extension SyntaxReader {
    /// What a statement here can start with. After one, what goes on with or ends the statement around it can too.
    func starters(afterStatement: Bool = true) -> [String] {
        guard let routine else { return CompletionKeywords.statementStarters }
        let around = openStatements.last ?? ""
        let closers: [String] = afterStatement || around.hasPrefix("BEGIN") ? CompletionKeywords.bodyClosers[around] ?? [] : []
        let declarations: [String] = takesDeclarations ? ["DECLARE"] : []
        let others: [String] = routine == .procedure ? CompletionKeywords.procedureStarters : CompletionKeywords.functionStarters
        return CompletionKeywords.bodyStarters + declarations + closers + others
    }

    mutating func readRoutineStatement(_ block: Int) {
        var context = ExpressionContext(clause: .other, block: block)
        let first = word
        switch first {
        case "BEGIN": readBegin()
        case "IF", "ELSEIF", "WHILE", "UNTIL", "CASE", "WHEN", "RETURN":
            if CompletionKeywords.compounds.contains(first) { openStatements.append(first) }
            next()
            context.followers = CompletionKeywords.bodyFollowers[first] ?? []
            // `CASE WHEN …`
            if first != "CASE" || word != "WHEN" { readExpression(context) }
            // Every WHEN of a CASE starts anew, its condition first.
            if first != "CASE", accept(context.followers.first ?? "") { offerNestedStatement() }
        case "LOOP", "REPEAT":
            openStatements.append(first)
            next()
            offerNestedStatement()
        case "THEN":
            next()
            offerNestedStatement()
        case "ELSE":
            // The last branch.
            if let around = openStatements.last, CompletionKeywords.compounds.contains(around) {
                openStatements[openStatements.count - 1] = around + " ELSE"
            }
            next()
            offerNestedStatement()
        case "END": readEnd()
        case "DECLARE": readDeclare(block)
        case "FETCH":
            while !atEnd, word != ";" { next() }
            offer(.nothing)
        default:
            guard isName, word(after: 1) == ":" else { return }
            next()
            next()
            offer(.statementStart, CompletionKeywords.labelled)
        }
    }

    private mutating func offerNestedStatement() {
        if atEnd { offer(.statementStart, starters(afterStatement: false)) }
    }

    /// BEGIN of a body, of MariaDB's `BEGIN NOT ATOMIC …` outside one, or of a transaction.
    private mutating func readBegin() {
        next()
        if routine == nil {
            offer(.keywords, CompletionKeywords.beginTargets.texts)
            guard acceptPhrase(CompletionKeywords.beginTargets) == "NOT ATOMIC" else { return offer(.nothing) }
            routine = .procedure
        }
        openStatements.append(opensHandler ? "BEGIN HANDLER" : "BEGIN")
        opensHandler = false
        takesDeclarations = true
        offerNestedStatement()
    }

    /// `END`, `END IF`, `END LOOP label`.
    private mutating func readEnd() {
        next()
        let last: String = openStatements.popLast() ?? ""
        let opened: String = last.split(separator: " ").first.map(String.init) ?? ""
        // The statement of a DECLARE … HANDLER: other declarations can follow.
        takesDeclarations = last == "BEGIN HANDLER"
        offer(.nothing, opened.isEmpty ? CompletionKeywords.compounds : opened == "BEGIN" ? [] : [opened])
        if CompletionKeywords.compounds.contains(word) { next() }
        if isName { next() }
        offer(.nothing)
    }

    /// `DECLARE a, b INT DEFAULT 0`, `DECLARE c CURSOR FOR SELECT …`, `DECLARE EXIT HANDLER FOR … statement`.
    private mutating func readDeclare(_ block: Int) {
        next()
        offer(.keywords, ["EXIT HANDLER FOR", "CONTINUE HANDLER FOR"])
        if (word == "EXIT" || word == "CONTINUE"), word(after: 1) == "HANDLER" || source.isLast(index) {
            next()
            offer(.keywords, ["HANDLER FOR"])
            accept("HANDLER")
            offer(.keywords, ["FOR"])
            accept("FOR")
            offer(.keywords, ["NOT FOUND", "SQLEXCEPTION", "SQLWARNING", "SQLSTATE"])
            while !atEnd, word != ";", word != "BEGIN", word != "SET", !startsStatement { next() }
            opensHandler = word == "BEGIN"
            return
        }
        while acceptName() != nil, accept(",") {}
        if accept("CURSOR") {
            offer(.keywords, ["FOR"])
            accept("FOR")
            offer(.keywords, ["SELECT", "WITH"])
            if word == "WITH" || startsQueryTerm { readQuery(block) }
            return
        }
        readDataType(["CURSOR FOR"] + CompletionKeywords.dataTypes)
        offer(.keywords, ["DEFAULT"])
        if accept("DEFAULT") {
            var context = ExpressionContext(clause: .other, block: block)
            context.startsItem = false
            readExpression(context)
        }
    }
}

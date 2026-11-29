import Foundation

/// Where an expression stands: what may start and follow its operands.
struct ExpressionContext {
    var clause: CompletionPosition.Clause
    var block: Int
    /// What may follow the finished expression: the likeliest first.
    var followers: [String] = []
    /// Offered before everything else where the expression starts (`DISTINCT`, `SELECT`).
    var openers: [String] = []
    var call: String?
    var startsItem = true
    /// `ON |`: whole conditions may stand here.
    var isJoinCondition = false
    /// The column whose values are written here (`IN (…)`, `SET a = …`).
    var comparedWith: [String]?
    var isEquality = false
    /// The columns of the row that the operand, a row too, is compared with; `nil` where none stands.
    var comparedRow: [[String]?] = []
    /// The same for a list whose items are compared with one column each.
    var itemColumns: [[String]?] = []
    /// The expression is an item of the list in `SyntaxReader.listed`.
    var isListItem = false
    /// No condition may stand here, only a sum (`POSITION(|`), or not even that (`MEMBER OF (|`).
    var isSum = false
    var isSimple = false
    /// Sorts the rows of a set operation, whose names are those of its first branch.
    var sortsSetOperation = false

    /// The column that the item at `place` is compared with.
    func column(ofItem place: Int) -> [String]? { itemColumns.indices.contains(place) ? itemColumns[place] : nil }

    /// The expression is a condition, not an argument in one.
    var isCondition: Bool { call == nil && (clause == .on || clause == .where || clause == .having) }
}

/// What an expression turned out to be.
struct ExpressionSummary {
    /// The name the whole expression is.
    var path: [String]?
    /// The column the whole expression is, parentheses aside.
    var column: [String]?
    /// It is, or ends with, a finished condition.
    var isPredicate = false
    /// `*` or `t.*`.
    var star: [String]?
    var isEmpty = true
    var hasAggregate = false
}

/// How far an expression is read: an alternation of operands and what joins them.
struct ExpressionState {
    /// A CASE whose END has not been read, with what it interrupts.
    struct OpenCase {
        enum Part { case value, when, then, otherwise }

        var part = Part.value
        /// `CASE column WHEN |`.
        var column: [String]?
        var isCompared: Bool
        var sideOperands: Int
    }

    /// What the grammar still lets follow the operand read last: MySQL's `bit_expr`, `predicate`, `bool_pri` and `expr`.
    enum Reach {
        /// Any operator.
        case operand
        /// The other side of REGEXP: arithmetic, then as after a predicate.
        case sum
        /// The other side of LIKE: ESCAPE and COLLATE, then as after a predicate.
        case pattern
        /// `a IN (1) |`: comparisons, IS, AND, OR.
        case predicate
        /// `a IS TRUE |`: AND, OR.
        case test
        /// `SET a = DEFAULT |`: no operator.
        case nothing
        /// `INTERVAL 1 DAY |` at the start: `+` alone.
        case interval
        /// `a + INTERVAL 1 DAY |`: no COLLATE.
        case dateSum
    }

    var expectsOperand = true
    /// What the next operand can be followed by, and what the last one can.
    var ceiling = Reach.operand
    var reach = Reach.operand
    /// A whole expression may start (`NOT a`), not just the other side of an operator.
    var expectsExpression = true
    /// No operand or operator has been read.
    var isAtStart = true
    var startsItem: Bool
    var comparedWith: [String]?
    var isEquality: Bool
    /// A comparison of the current predicate has begun (`a = |`).
    var isCompared = false
    /// `a = |`: ANY, SOME and ALL may start the other side.
    var allowsQuantifier = false
    /// Operands read on this side of the comparison: a side of one operand can be a column.
    var sideOperands = 0
    /// The last operand, when it is a column.
    var column: [String]?
    /// The last operand's columns, when it is a row.
    var row: [[String]?] = []
    /// The row on the other side of the comparison.
    var comparedRow: [[String]?]
    /// AND, OR, … stand in the expression.
    var isLogical = false
    /// The block of the last operand, when it is a subquery.
    var subquery: Int?
    /// The last operand, when it is a call.
    var call: String?
    var endsWithString = false
    /// `BETWEEN a |`: the next AND belongs to it. The column tested, if any.
    var awaitsBetweenAnd = false
    var betweenColumn: [String]?
    /// `INTERVAL 1 |`: a unit follows.
    var awaitsUnit = false
    /// The interval stands at the start, where only `+` can follow it.
    var intervalLeads = false
    var cases: [OpenCase] = []
    var summary = ExpressionSummary()

    init(_ context: ExpressionContext) {
        startsItem = context.startsItem
        comparedWith = context.comparedWith
        isEquality = context.isEquality
        comparedRow = context.comparedRow
    }

    /// An operand has been read.
    mutating func finishOperand(column path: [String]? = nil, row columns: [[String]?] = [], subquery block: Int? = nil, call name: String? = nil,
                                isString: Bool = false) {
        expectsOperand = false
        expectsExpression = false
        reach = ceiling
        isAtStart = false
        startsItem = false
        summary.isEmpty = false
        sideOperands += 1
        column = sideOperands == 1 ? path : nil
        row = sideOperands == 1 ? columns : []
        comparedRow = []
        summary.column = column
        subquery = block
        call = name
        endsWithString = isString
        comparedWith = nil
        isEquality = false
    }

    /// An operator has been read: the other side of a comparison with `column`, or more of the same side.
    mutating func expectOperand(comparedWith path: [String]? = nil, isEquality equality: Bool = false, isComparison: Bool = false) {
        comparedRow = isComparison ? row : []
        row = []
        summary.column = nil
        expectsOperand = true
        expectsExpression = false
        if isComparison { ceiling = .operand }
        isAtStart = false
        startsItem = false
        comparedWith = path
        isEquality = equality && (path != nil || !comparedRow.isEmpty)
        allowsQuantifier = false
        summary.path = nil
        summary.star = nil
        summary.isEmpty = false
        if isComparison {
            isCompared = true
            sideOperands = 0
        }
    }

    /// AND, OR, WHEN, …: the next predicate starts.
    mutating func expectPredicate(startsItem starts: Bool = true) {
        expectOperand()
        expectsExpression = true
        ceiling = .operand
        isCompared = false
        sideOperands = 0
        startsItem = starts
        awaitsUnit = false
        awaitsBetweenAnd = false
    }

    /// What has been read is a finished predicate or test: it is the one operand of what follows, and no column.
    mutating func finishPredicate(_ reach: Reach) {
        self.reach = reach
        isCompared = true
        column = nil
        row = []
        summary.column = nil
        sideOperands = 2
    }

    /// A sign, `!`, a placeholder's colon: the operand to come is no plain column.
    mutating func prefixOperand() {
        expectsExpression = false
        isAtStart = false
        startsItem = false
        sideOperands += 1
    }

    /// A condition may start or end here: its operators come before those of a value.
    func isCondition(in context: ExpressionContext) -> Bool {
        guard let part = cases.last?.part else { return context.isCondition }
        return part == .when && cases.last?.column == nil
    }
}

extension SyntaxReader {
    /// Reads an expression up to what cannot belong to it: a comma, `)`, AS, an alias, the next clause.
    @discardableResult
    mutating func readExpression(_ context: ExpressionContext) -> ExpressionSummary {
        let aggregatesBefore = aggregates
        var state = ExpressionState(context)
        while true {
            if atEnd {
                offerInExpression(state, context)
                break
            }
            let goesOn: Bool = state.expectsOperand ? readOperand(&state, context) : readContinuation(&state, context)
            if !goesOn { break }
        }
        state.summary.hasAggregate = aggregates > aggregatesBefore
        state.summary.isPredicate = state.isCompared || state.isLogical
        return state.summary
    }

    /// Comma-separated expressions, each with what `suffix` reads after it (a sort direction).
    mutating func readExpressionList(_ context: ExpressionContext, suffix: (inout SyntaxReader) -> Void = { _ in }) {
        let outerList = listed
        listed = []
        var context = context
        context.isListItem = true
        repeat {
            let summary = readExpression(context)
            if let path = summary.path { listed.append(path) }
            suffix(&self)
        } while accept(",")
        listed = outerList
    }

    /// `a ASC, b DESC`.
    mutating func readSortKeys(_ context: ExpressionContext) {
        let followers = context.followers
        var context = context
        context.followers = CompletionKeywords.sortDirections + followers
        readExpressionList(context) { (reader: inout SyntaxReader) -> Void in
            if reader.accept("ASC") || reader.accept("DESC") { reader.offer(.keywords, followers) }
        }
    }

    // MARK: Positions

    private mutating func offerInExpression(_ state: ExpressionState, _ context: ExpressionContext) {
        guard found == nil else { return }
        guard state.expectsOperand else {
            offer(state.awaitsUnit ? .intervalUnit : .keywords, continuationKeywords(state, context), block: nil)
            return
        }
        var operand = CompletionPosition.Operand(clause: context.clause, startsItem: state.startsItem)
        operand.comparedWith = state.comparedWith
        operand.isEquality = state.isEquality && state.comparedWith != nil
        operand.call = context.call
        operand.ordersSetOperation = context.sortsSetOperation
        if context.isListItem { operand.listed = listed }
        let isJoinCondition = context.isJoinCondition && state.isAtStart
        offer(isJoinCondition ? .joinCondition(operand) : .operand(operand), operandKeywords(state, context),
              block: context.sortsSetOperation ? context.block : nil)
    }

    private func operandKeywords(_ state: ExpressionState, _ context: ExpressionContext) -> [String] {
        var keywords: [String] = state.isAtStart ? context.openers : []
        if state.cases.last?.part == .value, state.sideOperands == 0 { keywords.append("WHEN") }
        if state.isAtStart, context.call == nil, context.clause == .set || context.clause == .values { keywords.append("DEFAULT") }
        // Columns only.
        if context.call == "MATCH" || context.call == "VALUES" { return [] }
        if state.startsItem, state.isCondition(in: context) {
            keywords += CompletionKeywords.predicateStarters
        } else if state.isCompared, state.sideOperands == 0, !state.awaitsUnit {
            keywords += CompletionKeywords.comparandStarters
            if state.allowsQuantifier { keywords += CompletionKeywords.quantifiers }
        } else {
            keywords += CompletionKeywords.valueStarters
        }
        return state.expectsExpression && !context.isSum ? keywords : keywords.filter { !$0.hasPrefix("NOT") }
    }

    private func continuationKeywords(_ state: ExpressionState, _ context: ExpressionContext) -> [String] {
        if state.awaitsUnit { return CompletionKeywords.intervalUnits }
        if state.awaitsBetweenAnd { return ["AND"] }
        if state.reach == .interval { return [] }
        if state.reach == .nothing || context.call == "MATCH" || context.call == "VALUES" { return state.cases.isEmpty ? context.followers : [] }
        if state.summary.star != nil { return context.followers.filter { $0 != "AS" } }
        let followers: [String]
        switch state.cases.last?.part {
        case .value: followers = ["WHEN"]
        case .when: followers = ["THEN"]
        case .then: followers = ["WHEN", "ELSE", "END"]
        case .otherwise: followers = ["END"]
        case nil: followers = context.followers
        }
        // What these need comes before anything else.
        if state.call == "MATCH" { return ["AGAINST"] }
        if let call = state.call, CompletionKeywords.windowFunctions.contains(call) { return ["OVER"] }
        if context.isSum { return followers + (context.isSimple ? ["COLLATE"] : CompletionKeywords.otherOperators(.sum)) }
        var keywords: [String] = []
        let comparisons = CompletionKeywords.comparisons(state.reach)
        let logical: [String] = CompletionKeywords.logicalOperators
        if !state.isCondition(in: context) {
            keywords += followers + comparisons + logical
        } else if !state.isCompared {
            keywords += comparisons + logical + followers
        } else if state.cases.isEmpty {
            keywords += logical + followers + comparisons
        } else {
            keywords += followers + logical + comparisons
        }
        keywords += CompletionKeywords.otherOperators(state.reach)
        if let call = state.call, CompletionKeywords.aggregates.contains(call) { keywords.append("OVER") }
        return keywords
    }

    // MARK: Operands

    /// Reads what starts an operand, or a whole one; `false` when what is here ends the expression.
    private mutating func readOperand(_ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        switch source.kind(at: index) {
        case .string:
            while source.isString(at: index) { next() }
            state.finishOperand(isString: true)
        case .number, .variable:
            next()
            state.finishOperand()
        case .operator:
            readOperatorBeforeOperand(&state, context)
        case .punctuation:
            return readPunctuationBeforeOperand(&state, context)
        case .identifier, .keyword, .quotedIdentifier:
            return readWordOfOperand(&state, context)
        case .comment, .executableComment, nil:
            next()
        }
        return true
    }

    /// `*` is an operand where one starts an item, `?` always; a sign or anything else leaves the operand to come.
    private mutating func readOperatorBeforeOperand(_ state: inout ExpressionState, _ context: ExpressionContext) {
        let text = word
        next()
        switch text {
        case "*" where state.isAtStart:
            state.finishOperand()
            state.summary.star = []
        case "?":
            state.finishOperand()
        case "=", "<", ">", "<=", ">=", "<>", "!=", "<=>":
            state.expectOperand(isComparison: true)
        default:
            state.prefixOperand()
            // ODBC: `{d '2024-01-01'}`, `{fn NOW()}`.
            if text == "{", CompletionKeywords.escapeWords.contains(word) { next() }
        }
    }

    private mutating func readPunctuationBeforeOperand(_ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        switch word {
        case "(":
            readGroup(&state, context)
            return true
        case ")" where depth == 0, ".":
            next()
            return true
        default:
            return false
        }
    }

    private mutating func readWordOfOperand(_ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        let current = word
        if !state.cases.isEmpty, readCaseWord(current, &state) { return true }
        if readOperandPrefix(current, &state) { return true }
        if current == "EXISTS" {
            readQueryOperand(context)
            state.finishOperand()
            state.isCompared = true
            return true
        }
        if state.allowsQuantifier, CompletionKeywords.quantifiers.contains(current), word(after: 1) == "(" || source.isLast(index) {
            readQueryOperand(context)
            state.finishOperand()
            state.finishPredicate(.predicate)
            return true
        }
        return readNameOrWord(current, &state, context)
    }

    /// `EXISTS (SELECT …)`, `ANY (SELECT …)`.
    private mutating func readQueryOperand(_ context: ExpressionContext) {
        next()
        if atEnd { offerKeywords([]) }
        readQueryParentheses(context)
    }

    /// Words before an operand: CASE, NOT, INTERVAL, DISTINCT, …. An operator where an operand should be is skipped.
    private mutating func readOperandPrefix(_ current: String, _ state: inout ExpressionState) -> Bool {
        switch current {
        case "CASE":
            state.cases.append(ExpressionState.OpenCase(isCompared: state.isCompared, sideOperands: state.sideOperands))
            state.expectPredicate(startsItem: false)
        case "NOT":
            state.isAtStart = false
        case "INTERVAL":
            state.intervalLeads = state.sideOperands == 0
            state.expectOperand()
            state.awaitsUnit = true
        case "AND", "OR", "XOR":
            state.expectPredicate()
        default:
            let isQuantifier = state.allowsQuantifier && (word(after: 1) == "(" || source.isLast(index))
            guard CompletionKeywords.operandPrefixes.contains(current), !isQuantifier else { return false }
            state.isAtStart = false
            if current == "BINARY" {
                state.startsItem = false
                state.expectsExpression = false
            }
        }
        next()
        return true
    }

    private mutating func readNameOrWord(_ current: String, _ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        guard word(after: 1) == "(" else { return readPlainName(current, &state, context) }
        if current == "ROW" {
            next()
            readGroup(&state, context)
            return true
        }
        guard source.isName(at: index) || CompletionKeywords.callableReserved.contains(current) else {
            return readPlainName(current, &state, context)
        }
        readCall(source.name(at: index), &state, context)
        return true
    }

    /// A name, a literal, or a word no operand starts with.
    private mutating func readPlainName(_ current: String, _ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        // A function whose parentheses, or a literal whose string, are still to be written.
        let needsMore = CompletionKeywords.callableReserved.contains(current) && !CompletionKeywords.literalWords.contains(current)
            || CompletionKeywords.windowFunctions.contains(current) && SQLKeywords.reserved.contains(current)
            || CompletionKeywords.characterSetIntroducers.contains(current)
        if source.isLast(index), needsMore {
            next()
            offer(.nothing)
            state.finishOperand()
            return true
        }
        if source.isName(at: index) {
            if source.isString(at: index + 1), isLiteralPrefix(current) {
                next()
                return true
            }
            readPathOperand(&state, context)
            return true
        }
        if CompletionKeywords.literalWords.contains(current) {
            next()
            let isWhole = state.isAtStart && current == "DEFAULT"
            state.finishOperand()
            if isWhole { state.reach = .nothing }
            return true
        }
        // `WHERE | IN (SELECT …)`: the operand is still to be written.
        guard CompletionKeywords.operatorWords.contains(current) else { return false }
        state.finishOperand()
        return true
    }

    /// `DATE '…'`, `_utf8mb4'…'`.
    private func isLiteralPrefix(_ current: String) -> Bool {
        source.kind(at: index) != .quotedIdentifier && (CompletionKeywords.literalPrefixes.contains(current) || current.hasPrefix("_"))
    }

    /// `[[db.]t.]column`, `t.*`, `db.f(…)`.
    private mutating func readPathOperand(_ state: inout ExpressionState, _ context: ExpressionContext) {
        let path = readPath(of: .column)
        if word == "(", path.isComplete, let name = path.parts.last {
            readArguments(of: name, isQualified: path.parts.count > 1, &state, context)
            return
        }
        let isWhole = state.isAtStart
        if !path.isComplete, word == "*" {
            next()
            state.finishOperand()
            if isWhole { state.summary.star = path.parts }
            return
        }
        state.finishOperand(column: path.isComplete ? path.parts : nil)
        if isWhole, path.isComplete { state.summary.path = path.parts }
        if !path.isComplete, isWhole { state.summary.isEmpty = true }
    }

    // MARK: Between operands

    /// Reads what may follow an operand; `false` when what is here ends the expression.
    private mutating func readContinuation(_ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        switch source.kind(at: index) {
        case .operator:
            readOperator(&state)
            return true
        case .string where state.endsWithString:
            next()
            return true
        case .punctuation:
            switch word {
            case ")" where depth == 0, ".":
                next()
                return true
            case "(":
                readAnything(context.block)
                return true
            default:
                return false
            }
        case .keyword, .identifier:
            return readWordAfterOperand(&state, context)
        default:
            return false
        }
    }

    private mutating func readOperator(_ state: inout ExpressionState) {
        let text = word
        next()
        switch text {
        case "=", "<=>", "<>", "!=":
            state.expectOperand(comparedWith: state.column, isEquality: true, isComparison: true)
            state.allowsQuantifier = true
        case "<", ">", "<=", ">=":
            state.expectOperand(comparedWith: state.column, isComparison: true)
            state.allowsQuantifier = true
        case "&&", "||":
            state.isLogical = true
            state.expectPredicate()
        case "?", "}":
            break
        case "->", "->>":
            state.expectOperand()
            if readJSONPath() { state.finishOperand() }
        default:
            state.expectOperand()
        }
    }

    private mutating func readWordAfterOperand(_ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        let current = word
        if state.awaitsUnit {
            state.awaitsUnit = false
            if CompletionKeywords.intervalUnitWords.contains(current) {
                next()
                state.reach = state.intervalLeads ? .interval : .dateSum
                return true
            }
        }
        if state.awaitsBetweenAnd, current == "AND" {
            next()
            state.awaitsBetweenAnd = false
            state.expectOperand(comparedWith: state.betweenColumn, isComparison: true)
            return true
        }
        if !state.cases.isEmpty, readCaseWord(current, &state) { return true }
        guard readOperatorWord(current, &state, context) else { return false }
        // `a IS NULL` is no column any more.
        state.summary.path = nil
        return true
    }

    private mutating func readOperatorWord(_ current: String, _ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        switch current {
        case "IN": return readIn(&state, context)
        case "OVER":
            readOver(&state, context)
            return true
        case "AGAINST" where state.call == "MATCH":
            if source.isLast(index) {
                next()
                offer(.nothing)
                return true
            }
            readCall("AGAINST", &state, context)
            state.isCompared = true
            return true
        case "MEMBER" where word(after: 1) == "OF" || source.isLast(index):
            next()
            offer(.keywords, ["OF"])
            accept("OF")
            offer(.nothing)
            readMemberArray(context)
            state.finishOperand()
            state.finishPredicate(.predicate)
            return true
        case "WITHIN" where state.call != nil && word(after: 1) == "GROUP":
            next()
            next()
            readWindow(context)
            return true
        case "UNION", "EXCEPT", "INTERSECT":
            guard let first = state.subquery, depth > 0 else { return false }
            readSetOperations(first: first)
            return true
        default: return readPlainOperator(current, &state)
        }
    }

    /// The operators that are words, without parentheses of their own.
    private mutating func readPlainOperator(_ current: String, _ state: inout ExpressionState) -> Bool {
        switch current {
        case "AND", "OR", "XOR":
            next()
            state.isLogical = true
            state.expectPredicate()
        case "IS":
            next()
            offer(.keywords, CompletionKeywords.afterIs.texts)
            let test = acceptPhrase(CompletionKeywords.afterIs)
            state.finishPredicate(test?.hasSuffix("NULL") == true ? .predicate : .test)
        case "NOT":
            next()
            offer(.keywords, CompletionKeywords.afterNot)
        case "LIKE", "REGEXP", "RLIKE":
            next()
            state.expectOperand(comparedWith: state.column, isComparison: true)
            state.ceiling = current == "LIKE" ? .pattern : .sum
        case "BETWEEN":
            next()
            state.betweenColumn = state.column
            state.expectOperand(comparedWith: state.column, isComparison: true)
            state.awaitsBetweenAnd = true
        case "DIV", "MOD":
            next()
            state.expectOperand()
        case "ESCAPE" where state.reach == .pattern:
            next()
            state.expectOperand()
            state.ceiling = .predicate
        case "SOUNDS" where word(after: 1) == "LIKE" || source.isLast(index):
            next()
            offer(.keywords, ["LIKE"])
            accept("LIKE")
            state.expectOperand(comparedWith: state.column, isComparison: true)
            state.ceiling = .sum
        case "COLLATE":
            next()
            readCollation()
        case "IGNORE" where state.call != nil && word(after: 1) == "NULLS", "RESPECT" where state.call != nil && word(after: 1) == "NULLS":
            next()
            next()
            offer(.keywords, ["OVER"])
        default:
            return false
        }
        return true
    }

    /// WHEN, THEN, ELSE and END of the innermost CASE.
    private mutating func readCaseWord(_ current: String, _ state: inout ExpressionState) -> Bool {
        guard var open = state.cases.popLast() else { return false }
        switch current {
        case "WHEN":
            if open.part == .value, !state.expectsOperand { open.column = state.column }
            open.part = .when
            state.expectPredicate()
            if let column = open.column {
                state.expectOperand(comparedWith: column, isEquality: true, isComparison: true)
            }
        case "THEN":
            open.part = .then
            state.expectPredicate(startsItem: false)
        case "ELSE":
            open.part = .otherwise
            state.expectPredicate(startsItem: false)
        case "END":
            next()
            state.expectPredicate(startsItem: false)
            state.isCompared = open.isCompared
            state.sideOperands = open.sideOperands
            state.finishOperand()
            return true
        default:
            state.cases.append(open)
            return false
        }
        next()
        state.cases.append(open)
        return true
    }

    /// `a IN (…)`; `POSITION('a' IN b)` goes on with an operand, and IN BOOLEAN MODE is AGAINST's.
    private mutating func readIn(_ state: inout ExpressionState, _ context: ExpressionContext) -> Bool {
        if context.call == "AGAINST" { return false }
        next()
        if context.call != "POSITION" { offer(.nothing) }
        guard word == "(" else {
            state.expectOperand()
            return true
        }
        readValues(of: state, context)
        state.finishOperand()
        state.finishPredicate(.predicate)
        return true
    }

    /// `MEMBER OF (array)`: no list and no query.
    private mutating func readMemberArray(_ context: ExpressionContext) {
        var array = ExpressionContext(clause: context.clause, block: context.block)
        array.startsItem = false
        array.isSum = true
        array.isSimple = true
        readParentheses { (reader: inout SyntaxReader) -> Void in _ = reader.readExpression(array) }
    }

    /// The parentheses of IN: a query, or values of the column tested, or rows of those of the row tested.
    private mutating func readValues(of state: ExpressionState, _ context: ExpressionContext) {
        var values = ExpressionContext(clause: context.clause, block: context.block)
        values.openers = CompletionKeywords.queryStarters
        values.startsItem = false
        values.comparedWith = state.column
        values.comparedRow = state.row
        values.isEquality = state.column != nil || !state.row.isEmpty
        readParentheses { (reader: inout SyntaxReader) -> Void in reader.readQueryOrList(values) }
    }

    // MARK: Parentheses

    /// `( … )` where an operand stands: a subquery, a nested expression, or a row of several.
    private mutating func readGroup(_ state: inout ExpressionState, _ context: ExpressionContext) {
        let inner = contentContext(of: state, context)
        var content = ParenthesesContent()
        readParentheses { (reader: inout SyntaxReader) -> Void in content = reader.readQueryOrList(inner) }
        finishGroup(content, &state)
    }

    private func contentContext(of state: ExpressionState, _ context: ExpressionContext) -> ExpressionContext {
        var inner = context
        inner.followers = []
        inner.openers = CompletionKeywords.queryStarters
        inner.startsItem = state.startsItem
        inner.isJoinCondition = context.isJoinCondition && state.isAtStart
        inner.comparedWith = state.comparedWith
        inner.isEquality = state.isEquality
        inner.comparedRow = []
        inner.itemColumns = state.comparedRow
        inner.isListItem = false
        return inner
    }

    private func finishGroup(_ content: ParenthesesContent, _ state: inout ExpressionState) {
        let isRow = content.columns.count > 1
        state.finishOperand(column: isRow ? nil : content.columns.first ?? nil, row: isRow ? content.columns : [], subquery: content.subquery)
        // `(a = 1) |`: the predicate is complete already.
        if content.isPredicate { state.isCompared = true }
        // INTERVAL(1, 2) is the function.
        if isRow { state.awaitsUnit = false }
    }

    /// `( SELECT … )` where only a query can stand.
    private mutating func readQueryParentheses(_ context: ExpressionContext) {
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.offer(.keywords, CompletionKeywords.queryStarters)
            var inner = ExpressionContext(clause: context.clause, block: context.block)
            inner.startsItem = false
            reader.readQueryOrList(inner)
        }
    }

    /// What stands between parentheses in an expression.
    struct ParenthesesContent {
        /// The block of the query it is.
        var subquery: Int?
        /// The column each item of a list is, if it is one.
        var columns: [[String]?] = []
        var isPredicate = false

        mutating func add(_ item: ExpressionSummary) {
            columns.append(item.column)
            isPredicate = isPredicate || item.isPredicate
        }
    }

    /// The content of parentheses in an expression: a query, or expressions.
    @discardableResult
    mutating func readQueryOrList(_ context: ExpressionContext) -> ParenthesesContent {
        startsQuery(in: context) ? ParenthesesContent(subquery: readSubquery(in: context.block)) : readList(context)
    }

    private mutating func readSubquery(in parent: Int) -> Int {
        let block = openBlock(.select, nesting: .subquery, parent: parent)
        readQuery(block)
        closeBlock(block)
        return block
    }

    private mutating func readList(_ context: ExpressionContext) -> ParenthesesContent {
        var content = ParenthesesContent()
        var items = context
        while true {
            if !context.itemColumns.isEmpty { items.comparedWith = context.column(ofItem: content.columns.count) }
            content.add(readExpression(items))
            items.openers = []
            if accept(",") { continue }
            if atEnd || word == ")" || endsParentheses { return content }
            readAnything(context.block)
        }
    }

    /// Passes one token that nobody knows. In parentheses, queries are read all the same.
    mutating func readAnything(_ block: Int) {
        guard word == "(" else {
            next()
            return
        }
        var context = ExpressionContext(clause: .other, block: block)
        context.startsItem = false
        readParentheses { (reader: inout SyntaxReader) -> Void in reader.readQueryOrList(context) }
    }

    /// Reads on where a clause ended before something unknown (an operator is missing, a name is), up to a word that can
    /// end an expression.
    mutating func readUnknown(_ block: Int, followers: [String]) {
        let start = index
        readExpression(Self.unknownContext(block, followers))
        if index == start { readAnything(block) }
        if atEnd { offerKeywords(followers) }
    }

    /// A function of its own, as `offerKeywords` is, for the frame of `readUnknown`, which queries recurse through.
    private static func unknownContext(_ block: Int, _ followers: [String]) -> ExpressionContext {
        var context = ExpressionContext(clause: .other, block: block)
        context.startsItem = false
        context.followers = followers
        return context
    }

    /// A query starts here. `VALUES(a)` in an assignment is the function.
    func startsQuery(in context: ExpressionContext) -> Bool {
        switch word {
        case "SELECT", "TABLE": true
        case "WITH": true
        case "VALUES": word(after: 1) == "ROW" || (word(after: 1) == "(" && context.clause != .set)
        default: false
        }
    }
}

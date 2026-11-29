import Foundation

/// Function calls, windows, and the types and collations named in expressions.
extension SyntaxReader {
    /// `name(…)`, the name being here.
    mutating func readCall(_ name: String, _ state: inout ExpressionState, _ context: ExpressionContext) {
        next()
        readArguments(of: name, isQualified: false, &state, context)
    }

    /// The arguments of a call, in parentheses.
    mutating func readArguments(of name: String, isQualified: Bool, _ state: inout ExpressionState, _ context: ExpressionContext) {
        let call = name.uppercased()
        let known = isQualified ? "" : call
        var arguments = ExpressionContext(clause: context.clause, block: context.block)
        arguments.call = call
        arguments.startsItem = false
        arguments.openers = CompletionKeywords.callOpeners[known] ?? []
        arguments.followers = CompletionKeywords.callFollowers[known] ?? []
        readParentheses { (reader: inout SyntaxReader) -> Void in reader.readArguments(known, arguments) }
        state.finishOperand(call: known)
        guard CompletionKeywords.aggregates.contains(known) else { return }
        // `SUM(a) OVER (…)` is no aggregate.
        if word != "OVER" { aggregates += 1 }
    }

    private mutating func readArguments(_ call: String, _ context: ExpressionContext) {
        var context = context
        context.isSum = CompletionKeywords.callsOfSums.contains(call)
        context.isSimple = call == "JSON_VALUE"
        if CompletionKeywords.callsWithoutArguments.contains(call) { offer(.nothing) }
        if CompletionKeywords.callsWithUnit.contains(call) {
            readUnitArgument(call, followers: context.followers)
            context.followers = []
        }
        if startsQuery(in: context), word != "VALUES" {
            readQueryOrList(context)
            return
        }
        repeat {
            readExpression(context)
            context.openers = []
            // `SUBSTRING(s FROM 1 FOR 2)`
            if word == "FROM" { context.followers = call.hasPrefix("SUBSTR") ? ["FOR"] : [] }
            if word == "FOR" { context.followers = [] }
        } while readArgumentSeparator(call, context)
    }

    /// A unit before the other arguments; only EXTRACT takes those of several parts.
    private mutating func readUnitArgument(_ call: String, followers: [String]) {
        let units = CompletionKeywords.intervalUnits
        offer(.intervalUnit, call == "EXTRACT" ? units : units.filter { !$0.contains("_") })
        if CompletionKeywords.intervalUnitWords.contains(word) || isName { next() }
        offer(.keywords, followers)
    }

    /// Reads what separates arguments: a comma, or the words a call has instead; `false` at the end of the arguments.
    private mutating func readArgumentSeparator(_ call: String, _ context: ExpressionContext) -> Bool {
        switch word {
        case ",":
            next()
            readAfterComma(call)
        case "AS":
            next()
            readCastType()
        case "RETURNING":
            next()
            readDataType(CompletionKeywords.castTypes)
            readJSONReplies()
        case "NULL" where call == "JSON_VALUE", "DEFAULT" where call == "JSON_VALUE", "ERROR" where call == "JSON_VALUE":
            readJSONReplies()
        case "USING":
            next()
            readCharacterSet(orDefault: false)
            offer(.keywords)
        case "SEPARATOR":
            readSeparator()
        case "ORDER" where CompletionKeywords.callsWithOrder.contains(call):
            readOrderOfArguments(context)
        case "LIMIT" where CompletionKeywords.callsWithOrder.contains(call):
            readLimit(followers: [])
        case "FROM" where CompletionKeywords.callsWithFrom.contains(call), "FOR", "PLACING":
            next()
        case "IN" where call == "AGAINST", "WITH" where call == "AGAINST":
            if acceptPhrase(CompletionKeywords.matchModes) != nil { offer(.keywords) }
        default:
            if atEnd || word == ")" || endsParentheses { return false }
            readAnything(context.block)
        }
        return true
    }

    /// Where the argument after a comma is of a kind of its own.
    private mutating func readAfterComma(_ call: String) {
        switch call {
        case "CONVERT":
            readCastType()
        case "JSON_VALUE":
            readJSONPath()
            offer(.keywords, ["RETURNING"] + CompletionKeywords.jsonReplies.texts)
        default:
            if CompletionKeywords.callsWithInterval.contains(call) { offer(.keywords, ["INTERVAL"]) }
        }
    }

    private mutating func readCastType() {
        let type = readDataType(CompletionKeywords.castTypes)
        offer(.keywords, type == "CHAR" ? ["CHARACTER SET"] : [])
        if word == "CHARACTER" || word == "CHARSET", acceptPhrase(CompletionKeywords.characterSetOption) != nil {
            readCharacterSet(orDefault: false)
        }
        accept("ARRAY")
        offer(.keywords)
    }

    /// A JSON path is a string.
    @discardableResult
    mutating func readJSONPath() -> Bool {
        offer(.nothing)
        guard source.isString(at: index) else { return false }
        next()
        return true
    }

    /// `DEFAULT '0' ON EMPTY ERROR ON ERROR`.
    mutating func readJSONReplies() {
        var occasions = 0
        while occasions < 2 {
            offer(.keywords, CompletionKeywords.jsonReplies.texts.filter { occasions == 0 || !$0.hasSuffix("EMPTY") })
            guard let reply = acceptPhrase(CompletionKeywords.jsonReplies) else { return }
            if reply == "DEFAULT" {
                offer(.nothing)
                next()
                offer(.keywords, occasions == 0 ? CompletionKeywords.jsonOccasions.texts : ["ON ERROR"])
                guard let occasion = acceptPhrase(CompletionKeywords.jsonOccasions) else { return }
                occasions = occasion.hasSuffix("ERROR") ? 2 : occasions + 1
            } else {
                occasions = reply.hasSuffix("ERROR") ? 2 : occasions + 1
            }
        }
        offer(.keywords)
    }

    /// `GROUP_CONCAT(… ORDER BY a DESC)`.
    private mutating func readOrderOfArguments(_ context: ExpressionContext) {
        next()
        readBy()
        var keys = context
        keys.startsItem = true
        keys.followers = ["SEPARATOR", "LIMIT"]
        readSortKeys(keys)
    }

    private mutating func readSeparator() {
        next()
        offer(.nothing)
        if source.isString(at: index) { next() }
        offer(.keywords, ["LIMIT"])
    }

    /// BY after GROUP, ORDER or PARTITION.
    mutating func readBy() {
        offer(.keywords, ["BY"])
        accept("BY")
    }

    // MARK: Windows

    /// OVER and what follows it.
    mutating func readOver(_ state: inout ExpressionState, _ context: ExpressionContext) {
        next()
        offer(.window)
        if word == "(" {
            readWindow(context)
        } else if isName {
            next()
        }
        state.call = nil
    }

    /// `( [name] [PARTITION BY …] [ORDER BY …] [frame] )`.
    mutating func readWindow(_ context: ExpressionContext) {
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.offer(.window, CompletionKeywords.windowClauses)
            reader.readWindowSpecification(block: context.block)
        }
    }

    private mutating func readWindowSpecification(block: Int) {
        while !atEnd, word != ")" {
            switch word {
            case "PARTITION": readPartitionKeys(block)
            case "ORDER": readWindowOrder(block)
            default: if !readWindowPart() { return }
            }
        }
    }

    private mutating func readPartitionKeys(_ block: Int) {
        next()
        readBy()
        var keys = ExpressionContext(clause: .window, block: block)
        keys.followers = CompletionKeywords.windowClauses.filter { $0 != "PARTITION BY" }
        readExpressionList(keys)
    }

    private mutating func readWindowOrder(_ block: Int) {
        next()
        readBy()
        var keys = ExpressionContext(clause: .window, block: block)
        keys.followers = CompletionKeywords.windowClauses.filter { !$0.hasSuffix(" BY") }
        readSortKeys(keys)
    }

    /// The frame, the name of the window built on, or the unknown, which is skipped; `false` at a word that ends the
    /// parentheses.
    private mutating func readWindowPart() -> Bool {
        switch word {
        case "ROWS", "RANGE", "GROUPS":
            next()
            offer(.keywords, CompletionKeywords.windowFrameStarts)
            readWindowFrame()
        default:
            if isName {
                next()
                offer(.keywords, CompletionKeywords.windowClauses)
            } else if endsParentheses {
                return false
            } else {
                skipAnything()
            }
        }
        return true
    }

    /// `BETWEEN 1 PRECEDING AND CURRENT ROW`, or where the frame starts, after ROWS, RANGE or GROUPS.
    private mutating func readWindowFrame() {
        let isRange = accept("BETWEEN")
        if isRange { offer(.keywords, CompletionKeywords.windowFrameBounds.filter { $0 != "UNBOUNDED FOLLOWING" }) }
        readFrameBound(takes: isRange ? ["PRECEDING", "FOLLOWING"] : ["PRECEDING"])
        if isRange {
            offer(.keywords, ["AND"])
            if accept("AND") {
                offer(.keywords, CompletionKeywords.windowFrameBounds.filter { $0 != "UNBOUNDED PRECEDING" })
                readFrameBound(takes: ["PRECEDING", "FOLLOWING"])
            }
        }
        offer(.keywords)
        while !atEnd, word != ")", !endsParentheses { skipAnything() }
    }

    /// UNBOUNDED PRECEDING, CURRENT ROW, `1 FOLLOWING`, `INTERVAL 1 DAY PRECEDING`.
    private mutating func readFrameBound(takes directions: [String]) {
        if acceptPhrase(CompletionKeywords.windowFrames) != nil { return }
        guard !atEnd, word != ")", word != "AND", !endsParentheses else { return }
        let isInterval = accept("INTERVAL")
        offer(.nothing)
        skipAnything()
        if isInterval {
            offer(.intervalUnit, CompletionKeywords.intervalUnits)
            if CompletionKeywords.intervalUnitWords.contains(word) { next() }
        }
        offer(.keywords, directions)
        if word == "PRECEDING" || word == "FOLLOWING" { next() }
    }

    // MARK: Types, character sets, collations

    /// A data type with its length and the words that belong to it; its first word. What follows it is the caller's.
    @discardableResult
    mutating func readDataType(_ types: [String]) -> String {
        offer(.dataType, types)
        let first = word
        let isType = CompletionKeywords.typeWords.contains(first) || (isName && !CompletionKeywords.columnAttributes.starts.contains(first))
        guard isType else { return "" }
        next()
        switch first {
        case "DOUBLE": accept("PRECISION")
        case "NATIONAL", "LONG": if word == "VARCHAR" || word == "CHAR" || word == "CHARACTER" { next() }
        case "SIGNED", "UNSIGNED": if word == "INTEGER" || word == "INT" { next() }
        default: break
        }
        if word == "VARYING" { next() }
        // These are nothing without their parentheses.
        if CompletionKeywords.typesWithArguments.contains(first) { offer(.nothing) }
        skipParentheses()
        return first
    }

    /// The name after CHARACTER SET, NAMES or USING.
    mutating func readCharacterSet(orDefault: Bool = true) {
        offer(.characterSet, orDefault ? ["DEFAULT"] : [])
        if isName || source.isString(at: index) || word == "BINARY" || word == "DEFAULT" { next() }
    }

    mutating func readCollation() {
        offer(.collation)
        if isName || source.isString(at: index) || word == "BINARY" || word == "DEFAULT" { next() }
    }
}

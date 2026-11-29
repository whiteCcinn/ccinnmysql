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
        if CompletionKeywords.callsWithUnit.contains(call) {
            readUnitArgument(followers: context.followers)
            context.followers = []
        }
        if startsQuery(in: context), word != "VALUES" {
            readQueryOrList(context)
            return
        }
        repeat {
            readExpression(context)
            context.openers = []
            if word == "FROM" { context.followers = context.followers.filter { $0 != "FROM" } }
        } while readArgumentSeparator(call, context)
    }

    private mutating func readUnitArgument(followers: [String]) {
        offer(.intervalUnit, CompletionKeywords.intervalUnits)
        if CompletionKeywords.intervalUnitWords.contains(word) || isName { next() }
        offer(.keywords, followers)
    }

    /// Reads what separates arguments: a comma, or the words a call has instead; `false` at the end of the arguments.
    private mutating func readArgumentSeparator(_ call: String, _ context: ExpressionContext) -> Bool {
        switch word {
        case ",":
            next()
            if call == "CONVERT" { readDataType(CompletionKeywords.castTypes) }
        case "AS", "RETURNING":
            next()
            readDataType(CompletionKeywords.castTypes)
            accept("ARRAY")
        case "USING":
            next()
            readCharacterSet()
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

    private mutating func readWindowFrame() {
        while !atEnd, word != ")" {
            if let phrase = acceptPhrase(CompletionKeywords.windowFrames) {
                switch phrase {
                case "BETWEEN", "AND": offer(.keywords, CompletionKeywords.windowFrameBounds)
                default: offer(.keywords, ["AND"])
                }
            } else if endsParentheses {
                return
            } else {
                skipAnything()
                offer(.keywords, ["PRECEDING", "FOLLOWING"])
            }
        }
    }

    // MARK: Types, character sets, collations

    /// A data type with its length and the words that belong to it. What follows it is the caller's.
    mutating func readDataType(_ types: [String]) {
        offer(.dataType, types)
        let first = word
        let isType = CompletionKeywords.typeWords.contains(first) || (isName && !CompletionKeywords.columnAttributes.starts.contains(first))
        guard isType else { return }
        next()
        switch first {
        case "DOUBLE": accept("PRECISION")
        case "NATIONAL", "LONG": if word == "VARCHAR" || word == "CHAR" || word == "CHARACTER" { next() }
        case "SIGNED", "UNSIGNED": if word == "INTEGER" || word == "INT" { next() }
        default: break
        }
        if word == "VARYING" { next() }
        skipParentheses()
    }

    /// The name after CHARACTER SET, NAMES or USING.
    mutating func readCharacterSet() {
        offer(.characterSet, ["DEFAULT"])
        if isName || source.isString(at: index) || word == "BINARY" || word == "DEFAULT" { next() }
    }

    mutating func readCollation() {
        offer(.collation)
        if isName || source.isString(at: index) || word == "BINARY" || word == "DEFAULT" { next() }
    }
}

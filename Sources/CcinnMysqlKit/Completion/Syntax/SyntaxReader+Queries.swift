import Foundation

/// Queries: WITH, SELECT and its clauses, VALUES, TABLE, set operations.
extension SyntaxReader {
    /// `[WITH …] query {UNION query} [ORDER BY …]`, in `block`, which the caller created.
    mutating func readQuery(_ block: Int) {
        if word == "WITH" { readWith(block) }
        guard startsQueryTerm else {
            if atEnd { offerKeywords(CompletionKeywords.afterSetQuantifier) }
            return
        }
        blocks[block].verb = .select
        readQueryTerm(block, resultOf: nil)
        readSetOperations(first: block)
    }

    var startsQueryTerm: Bool {
        switch word {
        case "SELECT", "VALUES", "TABLE": true
        case "(": opensQuery(at: index) || opensNothing
        default: false
        }
    }

    /// Nothing but parentheses opens up to the end.
    private var opensNothing: Bool {
        var position = index
        while position < source.count {
            guard source.word(at: position) == "(", position - index < Self.maxDepth else { return false }
            position += 1
        }
        return true
    }

    /// The parentheses that open at `position` hold a query, however many more open before it.
    func opensQuery(at position: Int) -> Bool {
        var position = position
        let limit = position + Self.maxDepth
        while source.word(at: position) == "(", position < limit { position += 1 }
        return CompletionKeywords.queryStarters.contains(source.word(at: position))
    }

    /// One operand of set operations. `result` is the first branch when the clauses after an operand without
    /// parentheses apply to the result of them all.
    private mutating func readQueryTerm(_ block: Int, resultOf result: Int?) {
        switch word {
        case "SELECT":
            readSelect(block, resultOf: result)
        case "VALUES":
            readRows(block)
            readClauses(block, resultOf: result)
        case "TABLE":
            readTableTerm(block)
            readClauses(block, resultOf: result)
        default:
            readNestedQuery(block)
        }
    }

    private mutating func readNestedQuery(_ block: Int) {
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.readQuery(block)
            reader.closeBlock(block)
        }
        if atEnd { offerKeywords(followers(CompletionKeywords.afterQuery, block)) }
    }

    private mutating func readTableTerm(_ block: Int) {
        next()
        let start = index
        readTable(block, role: .from)
        blocks[block].outputs.append(SQLOutline.Output(value: .star(qualifier: []), alias: nil, range: range(from: start)))
        offer(.keywords, followers(CompletionKeywords.afterQuery, block))
    }

    /// `UNION [ALL] query …` after the query whose first block is `first`, and the clauses that apply to the result.
    mutating func readSetOperations(first: Int) {
        var last = first
        while CompletionKeywords.setOperators.contains(word) {
            closeBlock(last)
            next()
            offer(.keywords, CompletionKeywords.afterSetOperator)
            if accept("ALL") || accept("DISTINCT") { offer(.keywords, CompletionKeywords.afterSetQuantifier) }
            guard startsQueryTerm else { return }
            last = openBlock(.select, nesting: .setOperationBranch(first: first), parent: blocks[first].parent)
            readQueryTerm(last, resultOf: first)
        }
        // The caller closes the first branch, nobody else the last one.
        if last != first { closeBlock(last) }
        // After parenthesised queries only the clauses of the whole are left.
        readClauses(first, resultOf: first)
    }

    // MARK: WITH

    mutating func readWith(_ block: Int) {
        next()
        offer(.keywords, ["RECURSIVE"])
        let isRecursive = accept("RECURSIVE")
        repeat {
            offer(.nothing)
            // `WITH | AS (…)`: the name is still to be written.
            guard isName || word == "AS" else { return }
            readCommonTable(block, isRecursive: isRecursive)
        } while accept(",")
    }

    private mutating func readCommonTable(_ block: Int, isRecursive: Bool) {
        let start = index
        let name = acceptName()
        offer(.keywords, ["AS"])
        let columns: [String]? = word == "(" && !opensQuery(at: index) ? readNames { _ in .nothing } : nil
        offer(.keywords, ["AS"])
        var table = SQLOutline.CommonTable(name: name ?? "", columns: columns, body: nil, range: range(from: start), isRecursive: isRecursive)
        if accept("AS") || word == "(" {
            offer(.nothing)
            readParentheses { (reader: inout SyntaxReader) -> Void in
                reader.offer(.keywords, CompletionKeywords.queryStarters)
                guard reader.word == "WITH" || reader.startsQueryTerm else { return }
                let body = reader.openBlock(.select, nesting: .commonTable, parent: block)
                reader.readQuery(body)
                reader.closeBlock(body)
                table.body = body
            }
        }
        table.range = range(from: start)
        if name != nil { blocks[block].commonTables.append(table) }
    }

    // MARK: SELECT

    private mutating func readSelect(_ block: Int, resultOf result: Int?) {
        next()
        // The aggregates of a subquery are not those of the query around it.
        let outerAggregates = aggregates
        readOutputs(block)
        readClauses(block, resultOf: result)
        aggregates = outerAggregates
    }

    private mutating func readOutputs(_ block: Int) {
        var context = ExpressionContext(clause: .select, block: block)
        context.openers = CompletionKeywords.selectModifiers
        context.followers = followers(CompletionKeywords.afterOutput, block)
        while CompletionKeywords.selectModifierWords.contains(word) {
            next()
            context.openers = []
        }
        // Between items the comma may be missing: `SELECT a | b, c`.
        repeat {
            readOutput(block, context)
            context.openers = []
        } while accept(",") || startsOutput
    }

    private var startsOutput: Bool {
        switch source.kind(at: index) {
        case .string, .number, .variable: true
        default: isName || word == "CASE" || word == "("
        }
    }

    /// One item of a SELECT or RETURNING list, with its alias.
    mutating func readOutput(_ block: Int, _ context: ExpressionContext) {
        let start = index
        let summary = readExpression(context)
        let value: SQLOutline.Output.Value
        if let star = summary.star {
            value = .star(qualifier: star)
        } else if let path = summary.path {
            value = .column(path: path)
        } else if summary.isEmpty {
            return
        } else {
            value = .expression(hasAggregate: summary.hasAggregate)
        }
        var alias: String?
        if accept("AS") {
            offer(.nothing)
            if source.isString(at: index) || source.isAliasAfterAs(at: index) {
                alias = source.name(at: index)
                next()
            }
        } else if summary.star == nil, source.isString(at: index) || source.isAlias(at: index) {
            alias = source.name(at: index)
            next()
        }
        blocks[block].outputs.append(SQLOutline.Output(value: value, alias: alias, range: range(from: start)))
        if alias != nil { offer(.keywords, context.followers.filter { $0 != "AS" }) }
    }

    // MARK: VALUES and TABLE

    /// `VALUES ROW(…), …`, as a query: its columns are `column_0`, `column_1`, ….
    private mutating func readRows(_ block: Int) {
        next()
        offer(.keywords, ["ROW"])
        var isFirst = true
        repeat {
            offer(.keywords, ["ROW"])
            accept("ROW")
            let start = index
            offer(.nothing)
            readParentheses { (reader: inout SyntaxReader) -> Void in reader.readRow(block, from: start, isFirst: isFirst) }
            isFirst = false
        } while accept(",")
        offer(.keywords, followers(CompletionKeywords.afterQuery, block))
    }

    /// The values of a row; the first row has the columns.
    private mutating func readRow(_ block: Int, from start: Int, isFirst: Bool) {
        var context = ExpressionContext(clause: .values, block: block)
        context.startsItem = false
        var position = 0
        repeat {
            readExpression(context)
            if isFirst { addColumn(position, to: block, from: start) }
            position += 1
        } while accept(",")
    }

    private mutating func addColumn(_ position: Int, to block: Int, from start: Int) {
        let value = SQLOutline.Output.Value.expression(hasAggregate: false)
        blocks[block].outputs.append(SQLOutline.Output(value: value, alias: "column_\(position)", range: range(from: start)))
    }

    /// `[db.]table` as a source of `block`; its path.
    @discardableResult
    mutating func readTable(_ block: Int, role: CompletionPosition.TableRole, keywords: [String] = []) -> [String]? {
        offer(.table(role), keywords)
        guard isName else { return nil }
        let start = index
        let path = readPath(of: .table(role))
        blocks[block].sources.append(SQLOutline.Source(kind: .table(path: path.parts), alias: nil, columnAliases: nil,
                                                       range: range(from: start), isJoined: false))
        return path.parts
    }

    // MARK: Clauses

    /// Reads the clauses of a query up to its end: `)`, a set operator, the next statement. `result` as in `readQueryTerm`.
    mutating func readClauses(_ block: Int, resultOf result: Int?) {
        while !atEnd {
            switch CompletionKeywords.clauses[word] {
            case .from: readFrom(block)
            case .where: readCondition(.where, block, followers: CompletionKeywords.afterWhere)
            case .having: readCondition(.having, block, followers: CompletionKeywords.afterHaving)
            case .groupBy: readGroupBy(block)
            case .orderBy: readOrderBy(result ?? block, sortsResult: result != nil)
            case .window: readWindows(block)
            case .limit: readLimitClause(block)
            case .into: readInto(block)
            case .locking: readLocking(block)
            case nil: if !readUnknownClause(block) { return }
            }
        }
    }

    private mutating func readFrom(_ block: Int) {
        next()
        readSources(block, SourceList(followers: followers(CompletionKeywords.afterSource, block)))
    }

    private mutating func readLimitClause(_ block: Int) {
        guard accept("OFFSET") else {
            readLimit(followers: followers(CompletionKeywords.afterLimit, block))
            return
        }
        offer(.nothing)
        next()
        offer(.keywords, followers(CompletionKeywords.afterOffset, block))
    }

    /// A join whose FROM has been left for something unknown, or the unknown, which is skipped; `false` at the query's end.
    private mutating func readUnknownClause(_ block: Int) -> Bool {
        if word == ")" {
            guard depth == 0 else { return false }
            next()
            return true
        }
        if CompletionKeywords.setOperators.contains(word) || startsStatement || endsQuery { return false }
        let keywords = followers(CompletionKeywords.afterSource, block)
        if startsJoin || (word == "," && !blocks[block].sources.isEmpty) {
            readMoreSources(block, keywords)
        } else {
            readUnknown(block, followers: keywords)
        }
        return true
    }

    /// Joins after a clause that ended before them. A function of its own for the frames of nested queries.
    private mutating func readMoreSources(_ block: Int, _ followers: [String]) {
        readJoins(block, SourceList(followers: followers))
    }

    /// `keywords`, and what may follow the statement's query if `block` is at its level.
    func followers(_ keywords: [String], _ block: Int) -> [String] {
        let isStatement = depth == 0 && queryTail == nil
        let allowed: [String] = isStatement ? keywords : keywords.filter { !CompletionKeywords.statementOnly.contains($0) }
        guard let queryTail, queryTail.depth == depth else { return allowed }
        return allowed + queryTail.keywords
    }

    /// A word that starts another statement, or a clause of the statement around the query.
    private var endsQuery: Bool {
        switch word {
        case ";", "SET": return true
        case "ON": return word(after: 1) == "DUPLICATE" || (index + 1 == source.count && queryTail != nil)
        case "RETURNING": return queryTail != nil
        case "WITH": return queryTail != nil && ["CHECK", "CASCADED", "LOCAL", ""].contains(word(after: 1))
        default: return false
        }
    }

    /// A statement starts here, its `;` missing before it.
    var startsStatement: Bool {
        if CompletionKeywords.reservedStatementStarts.contains(word) { return true }
        if word == "REPLACE" { return word(after: 1) == "INTO" }
        return word == "WITH" && (word(after: 1) == "RECURSIVE" || (source.isName(at: index + 1) && ["AS", "("].contains(word(after: 2))))
    }

    mutating func readCondition(_ clause: CompletionPosition.Clause, _ block: Int, followers keywords: [String]) {
        next()
        var context = ExpressionContext(clause: clause, block: block)
        context.followers = followers(keywords, block)
        readExpression(context)
    }

    private mutating func readGroupBy(_ block: Int) {
        groupedBlocks.insert(block)
        next()
        readBy()
        var context = ExpressionContext(clause: .groupBy, block: block)
        context.followers = followers(CompletionKeywords.afterGroupBy, block)
        readExpressionList(context) { (reader: inout SyntaxReader) -> Void in
            if !reader.accept("ASC") { reader.accept("DESC") }
        }
        readRollup(followers: context.followers)
    }

    private mutating func readRollup(followers: [String]) {
        guard word == "WITH", word(after: 1) == "ROLLUP" || index + 1 == source.count else { return }
        next()
        offer(.keywords, ["ROLLUP"])
        accept("ROLLUP")
        offer(.keywords, followers.filter { $0 != "WITH ROLLUP" })
    }

    /// ORDER BY after several queries sorts their union: only its names can be used.
    mutating func readOrderBy(_ block: Int, sortsResult: Bool = false, followers keywords: [String] = CompletionKeywords.afterOrderBy) {
        next()
        readBy()
        var context = ExpressionContext(clause: .orderBy, block: block)
        context.followers = followers(keywords, block)
        context.sortsSetOperation = sortsResult
        readSortKeys(context)
    }

    mutating func readLimit(followers keywords: [String]) {
        next()
        var keywords = keywords
        repeat {
            offer(.nothing)
            if source.kind(at: index) == .number || source.kind(at: index) == .variable || word == "?" || (isName && word != "OFFSET") { next() }
            offer(.keywords, keywords)
            // `LIMIT 1, 2`
            keywords = keywords.filter { $0 != "OFFSET" }
        } while accept(",")
    }

    private mutating func readWindows(_ block: Int) {
        next()
        repeat {
            offer(.nothing)
            guard let name = acceptName() else { return }
            blocks[block].windows.append(name)
            offer(.keywords, ["AS"])
            accept("AS")
            offer(.nothing)
            readWindow(ExpressionContext(clause: .window, block: block))
            offer(.keywords, followers(CompletionKeywords.afterWindow, block))
        } while accept(",")
    }

    /// `INTO OUTFILE '…' …`, `INTO @a, @b`.
    private mutating func readInto(_ block: Int) {
        next()
        offer(.keywords, CompletionKeywords.intoTargets)
        let rest = blocks[block].sources.isEmpty ? CompletionKeywords.afterInto : CompletionKeywords.locking
        if word == "OUTFILE" || word == "DUMPFILE" {
            let hasRows = word == "OUTFILE"
            next()
            offer(.nothing)
            if source.isString(at: index) { next() }
            if hasRows { readRowFormat(followers: rest) }
        } else {
            repeat {
                offer(.nothing)
                if source.kind(at: index) == .variable || isName { next() }
            } while accept(",")
        }
        offer(.keywords, followers(rest, block))
    }

    /// `CHARACTER SET utf8mb4 FIELDS TERMINATED BY ',' ENCLOSED BY '"' LINES TERMINATED BY '\n'` of SELECT … INTO OUTFILE and
    /// LOAD DATA, each part at most once and in this order.
    mutating func readRowFormat(followers: [String]) {
        var options = CompletionKeywords.rowFormatOptions.texts.filter { $0.hasPrefix("CHARACTER") || $0.hasPrefix("FIELDS") || $0.hasPrefix("LINES") }
        while true {
            offer(.keywords, options + followers)
            guard let option = acceptPhrase(CompletionKeywords.rowFormatOptions) else { return }
            if option == "CHARACTER SET" {
                readCharacterSet(orDefault: false)
                options.removeAll { $0 == option }
            } else {
                offer(.nothing)
                if source.isString(at: index) { next() }
                let isOfLines = option.hasPrefix("LINES") || option == "STARTING BY"
                    || (option == "TERMINATED BY" && options.contains("STARTING BY")) || (option == "TERMINATED BY" && !options.contains("ENCLOSED BY"))
                options = Self.rowFormat(after: option, ofLines: isOfLines)
            }
        }
    }

    /// What can follow an option of rows or lines.
    private static func rowFormat(after option: String, ofLines: Bool) -> [String] {
        let last = option.split(separator: " ").dropFirst(option.hasPrefix("FIELDS") || option.hasPrefix("COLUMNS") || option.hasPrefix("LINES") ? 1 : 0)
            .joined(separator: " ")
        if ofLines { return ["TERMINATED BY", "STARTING BY"].filter { $0 != last } }
        let fields = ["TERMINATED BY", "ENCLOSED BY", "OPTIONALLY ENCLOSED BY", "ESCAPED BY"].filter { $0 != last }
        return fields + ["LINES TERMINATED BY", "LINES STARTING BY"]
    }

    private mutating func readLocking(_ block: Int) {
        if word == "LOCK" {
            if acceptPhrase(CompletionKeywords.shareLock) != nil { offer(.keywords, followers([], block)) }
            return
        }
        next()
        offer(.keywords, CompletionKeywords.forLocks.texts)
        guard acceptPhrase(CompletionKeywords.forLocks) != nil else { return }
        let more = followers(CompletionKeywords.rowLocks, block)
        offer(.keywords, ["OF"] + CompletionKeywords.lockOptions.texts + more)
        if accept("OF") {
            repeat {
                offer(.table(.source))
                if isName { next() }
            } while accept(",")
            offer(.keywords, CompletionKeywords.lockOptions.texts + more)
        }
        if acceptPhrase(CompletionKeywords.lockOptions) != nil { offer(.keywords, more) }
    }
}

import Foundation

/// The tables of a FROM list, an UPDATE, a multi-table DELETE.
struct SourceList {
    /// The clauses that may follow the list, the likeliest first.
    var followers: [String]
    var role: CompletionPosition.TableRole = .from
    /// Offered with the first table (`LOW_PRIORITY`).
    var openers: [String] = []
    /// The list stands in parentheses: `(a JOIN b)`.
    var isParenthesized = false
}

/// How a source is introduced.
private enum Introduction {
    case first, comma, join(needsCondition: Bool)

    var isJoin: Bool {
        if case .join = self { return true }
        return false
    }
}

extension SyntaxReader {
    /// `a [AS] x, b JOIN c ON …`.
    mutating func readSources(_ block: Int, _ list: SourceList) {
        readSource(block, list, .first)
        readJoins(block, list)
    }

    var startsJoin: Bool {
        guard CompletionKeywords.joins.starts.contains(word) else { return false }
        return word != "LEFT" && word != "RIGHT" || word(after: 1) != "("
    }

    /// What follows the first source: joins with their conditions, and more sources after commas.
    mutating func readJoins(_ block: Int, _ list: SourceList) {
        while true {
            if accept(",") {
                readSource(block, list, .comma)
            } else if startsJoin {
                readJoin(block, list)
            } else if word == "ON", word(after: 1) != "DUPLICATE" {
                readJoinCondition(block, list)
            } else if word == "USING" {
                readJoinColumns(list)
            } else {
                return
            }
        }
    }

    private mutating func readJoin(_ block: Int, _ list: SourceList) {
        guard let phrase = acceptPhrase(CompletionKeywords.joins) else { return }
        readSource(block, list, .join(needsCondition: !phrase.hasPrefix("NATURAL") && phrase != "CROSS JOIN"))
    }

    private mutating func readJoinCondition(_ block: Int, _ list: SourceList) {
        next()
        var context = ExpressionContext(clause: .on, block: block)
        context.isJoinCondition = true
        context.followers = CompletionKeywords.joinPhrases + list.followers.filter { !CompletionKeywords.joinPhrases.contains($0) }
        readExpression(context)
    }

    private mutating func readJoinColumns(_ list: SourceList) {
        next()
        offer(.nothing)
        _ = readNames { (names: [String]) -> CompletionPosition.Slot in .column(.using, listed: names) }
        offer(.keywords, list.followers)
    }

    // MARK: One source

    private mutating func readSource(_ block: Int, _ list: SourceList, _ introduction: Introduction) {
        let role: CompletionPosition.TableRole
        switch introduction {
        case .first: role = list.role
        case .comma: role = .from
        case .join: role = .join
        }
        if case .first = introduction { offer(.table(role), list.openers) } else { offer(.table(role), ["LATERAL"]) }
        let start = index
        // `{ OJ a LEFT JOIN b ON … }`
        if accept("{") { accept("OJ") }
        switch word {
        case "(":
            readSourceParentheses(block, list, introduction)
        case "LATERAL":
            next()
            offer(.nothing)
            readDerived(block, list, introduction, nesting: .lateral, from: start)
        case "DUAL":
            next()
            offer(.keywords, list.followers)
        default:
            if isName { readTableOrFunction(block, list, introduction, role: role) }
        }
    }

    private mutating func readTableOrFunction(_ block: Int, _ list: SourceList, _ introduction: Introduction,
                                              role: CompletionPosition.TableRole) {
        let start = index
        let path = readPath(of: .table(role))
        guard path.isComplete else { return }
        var kind = SQLOutline.Source.Kind.table(path: path.parts)
        if word == "(", let name = path.parts.last {
            kind = .function(name: name, columns: readTableFunction(named: name, block))
        }
        append(kind, to: block, list, introduction, path: path.parts, from: start)
    }

    /// `( SELECT … ) d`, or `(a JOIN b ON …)`.
    private mutating func readSourceParentheses(_ block: Int, _ list: SourceList, _ introduction: Introduction) {
        if opensDerivedTable {
            readDerived(block, list, introduction, nesting: .derivedTable, from: index)
        } else {
            readSourceGroup(block, list, introduction)
        }
    }

    /// The parenthesis here holds a query, or nothing yet.
    private var opensDerivedTable: Bool {
        let opening = word(after: 1)
        return CompletionKeywords.queryStarters.contains(opening) || opening == ")" || source.isLast(index) || endsSources(at: index + 1)
    }

    private mutating func readSourceGroup(_ block: Int, _ list: SourceList, _ introduction: Introduction) {
        let start = index
        let before = blocks[block].sources.count
        readParentheses { (reader: inout SyntaxReader) -> Void in reader.readGroupedSources(block, list, introduction) }
        // `((SELECT …) UNION (SELECT …)) d`: the alias of the one derived table inside.
        if blocks[block].sources.count == before + 1, let last = blocks[block].sources.last, last.alias == nil, case .derived = last.kind {
            blocks[block].sources.removeLast()
            append(last.kind, to: block, list, introduction, path: nil, from: start)
        } else {
            offer(.keywords, afterSource(list, introduction))
        }
    }

    private mutating func readGroupedSources(_ block: Int, _ list: SourceList, _ introduction: Introduction) {
        var inner = list
        inner.role = introduction.isJoin ? .join : .from
        inner.followers = []
        inner.openers = CompletionKeywords.queryStarters
        inner.isParenthesized = true
        readSource(block, inner, introduction.isJoin ? introduction : .first)
        readJoins(block, inner)
    }

    /// A clause starts here: the parenthesis before it is unfinished.
    private func endsSources(at position: Int) -> Bool {
        let word = source.word(at: position)
        return CompletionKeywords.queryClauses.contains(word) && word != "SELECT"
    }

    private mutating func readDerived(_ block: Int, _ list: SourceList, _ introduction: Introduction, nesting: SQLOutline.Nesting,
                                      from start: Int) {
        var body: Int?
        readParentheses { (reader: inout SyntaxReader) -> Void in body = reader.readDerivedQuery(block, introduction, nesting: nesting) }
        // `((SELECT …) UNION (SELECT …)) d`
        if let body, list.isParenthesized, CompletionKeywords.setOperators.contains(word) { readSetOperations(first: body) }
        append(.derived(block: body), to: block, list, introduction, path: nil, from: start)
    }

    private mutating func readDerivedQuery(_ block: Int, _ introduction: Introduction, nesting: SQLOutline.Nesting) -> Int? {
        offer(nesting == .lateral ? .keywords : .table(introduction.isJoin ? .join : .from), CompletionKeywords.queryStarters)
        guard word == "WITH" || startsQueryTerm else { return nil }
        let body = openBlock(.select, nesting: nesting, parent: block)
        readQuery(body)
        closeBlock(body)
        return body
    }

    // MARK: After a source

    /// Adds a source to `block` with what belongs to it after its name: partitions, alias, index hints.
    private mutating func append(_ kind: SQLOutline.Source.Kind, to block: Int, _ list: SourceList, _ introduction: Introduction,
                                 path: [String]?, from start: Int) {
        var added = SQLOutline.Source(kind: kind, alias: nil, columnAliases: nil, range: range(from: start), isJoined: introduction.isJoin)
        let position = blocks[block].sources.count
        blocks[block].sources.append(added)
        while true {
            offerAfterSource(added, list, introduction, path: path)
            if word == "PARTITION", word(after: 1) == "(" || index + 1 >= source.count {
                next()
                offer(.nothing)
                skipParentheses()
            } else if word == "FOR", word(after: 1) == "SYSTEM_TIME" {
                readSystemTime(block)
            } else if startsIndexHint {
                readIndexHint(path: path ?? [])
            } else if added.alias == nil, readAlias(of: &added, path: path) {
                added.range = range(from: start)
                blocks[block].sources[position] = added
            } else {
                break
            }
        }
        accept("}")
    }

    private mutating func offerAfterSource(_ added: SQLOutline.Source, _ list: SourceList, _ introduction: Introduction, path: [String]?) {
        guard atEnd else { return }
        var keywords = afterSource(list, introduction)
        if added.alias == nil { keywords += path == nil ? ["AS"] : ["AS", "PARTITION"] }
        if path != nil { keywords += CompletionKeywords.indexHints }
        guard added.alias == nil, let path else {
            offer(.keywords, keywords)
            return
        }
        offer(.tableAlias(path: path), keywords)
    }

    /// The clauses after a source; a joined one takes its condition first.
    private func afterSource(_ list: SourceList, _ introduction: Introduction) -> [String] {
        if case .join(needsCondition: true) = introduction { return ["ON", "USING"] + list.followers }
        return list.followers
    }

    private mutating func readAlias(of added: inout SQLOutline.Source, path: [String]?) -> Bool {
        if accept("AS") {
            offer(path.map { .tableAlias(path: $0) } ?? .nothing)
            guard source.isAliasAfterAs(at: index) else { return false }
        } else if !source.isAlias(at: index) {
            return false
        }
        added.alias = source.name(at: index)
        next()
        if word == "(" { added.columnAliases = readNames { _ in .nothing } }
        return true
    }

    private var startsIndexHint: Bool {
        guard word == "FORCE" || word == "USE" || word == "IGNORE" else { return false }
        let following = word(after: 1)
        return following == "INDEX" || following == "KEY" || index + 1 >= source.count
    }

    /// `FORCE INDEX [FOR ORDER BY] (a, b)`.
    private mutating func readIndexHint(path: [String]) {
        next()
        offer(.keywords, ["INDEX", "KEY"])
        if !accept("INDEX") { accept("KEY") }
        offer(.keywords, CompletionKeywords.indexHintPurposes.texts)
        _ = acceptPhrase(CompletionKeywords.indexHintPurposes)
        _ = readNames { _ in .index(table: path) }
    }

    /// MariaDB: `t FOR SYSTEM_TIME AS OF '…'`, `… ALL`, `… FROM a TO b`, `… BETWEEN a AND b`.
    private mutating func readSystemTime(_ block: Int) {
        next()
        next()
        offer(.keywords, ["AS OF", "ALL", "BETWEEN", "FROM"])
        if accept("ALL") { return }
        let context = ExpressionContext(clause: .other, block: block)
        if accept("AS") {
            offer(.keywords, ["OF"])
            accept("OF")
            accept("TRANSACTION")
            readSystemTimePoint(context)
        } else if accept("FROM") {
            readSystemTimePoint(context)
            if accept("TO") { readSystemTimePoint(context) }
        } else if accept("BETWEEN") {
            readSystemTimePoint(context)
            if accept("AND") { readSystemTimePoint(context) }
        }
    }

    /// A literal or a call: not a whole expression, since the table's alias follows.
    private mutating func readSystemTimePoint(_ context: ExpressionContext) {
        offer(.operand(CompletionPosition.Operand(clause: context.clause, startsItem: false)), CompletionKeywords.valueStarters)
        if source.isString(at: index + 1) { next() }
        if word != "AS" { next() }
        if word == "(" { skipParentheses() }
    }

    // MARK: Table functions

    /// The arguments of a table function and the columns it declares.
    private mutating func readTableFunction(named name: String, _ block: Int) -> [String] {
        var columns: [String] = []
        var context = ExpressionContext(clause: .from, block: block)
        context.call = name.uppercased()
        context.startsItem = false
        context.followers = ["COLUMNS"]
        readParentheses { (reader: inout SyntaxReader) -> Void in
            while true {
                reader.readExpression(context)
                if reader.accept(",") { continue }
                if reader.accept("COLUMNS") {
                    reader.offer(.nothing)
                    reader.readJSONColumns(into: &columns)
                }
                if reader.atEnd || reader.word == ")" || reader.endsParentheses { return }
                reader.skipAnything()
            }
        }
        return columns
    }

    /// `(id FOR ORDINALITY, a INT PATH '$.a', NESTED PATH '$.b[*]' COLUMNS (…))`.
    private mutating func readJSONColumns(into columns: inout [String]) {
        var found: [String] = []
        readParentheses { (reader: inout SyntaxReader) -> Void in
            while true {
                reader.offer(.keywords, ["NESTED PATH"])
                if reader.word == "NESTED" {
                    reader.next()
                    reader.offer(.keywords, ["PATH"])
                    reader.accept("PATH")
                    if reader.source.isString(at: reader.index) { reader.next() }
                    reader.offer(.keywords, ["COLUMNS"])
                    if reader.accept("COLUMNS") { reader.readJSONColumns(into: &found) }
                } else if let name = reader.acceptName() {
                    found.append(name)
                    reader.readJSONColumn()
                }
                while !reader.atEnd, reader.word != ",", reader.word != ")", !reader.endsParentheses { reader.skipAnything() }
                guard reader.accept(",") else { return }
            }
        }
        columns += found
    }

    private mutating func readJSONColumn() {
        if accept("FOR") {
            offer(.keywords, ["ORDINALITY"])
            return
        }
        readDataType(["FOR ORDINALITY"] + CompletionKeywords.dataTypes)
        offer(.keywords, ["PATH", "EXISTS PATH"])
        accept("EXISTS")
        offer(.keywords, ["PATH"])
        accept("PATH")
        offer(.nothing)
        if source.isString(at: index) { next() }
        offer(.keywords, ["DEFAULT", "NULL ON EMPTY", "NULL ON ERROR", "ERROR ON EMPTY", "ERROR ON ERROR"])
    }
}

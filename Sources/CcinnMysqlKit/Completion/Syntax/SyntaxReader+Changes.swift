import Foundation

/// INSERT, REPLACE, UPDATE, DELETE, LOAD DATA.
extension SyntaxReader {
    // MARK: INSERT

    mutating func readInsert(_ block: Int, verb: SQLOutline.Verb) {
        blocks[block].verb = verb
        next()
        offer(.keywords, CompletionKeywords.insertPrefixes)
        while CompletionKeywords.insertModifierWords.contains(word) {
            next()
            offer(.keywords, ["INTO"])
        }
        accept("INTO")
        accept("TABLE")
        guard let target = readTable(block, role: .target) else { return }
        offer(.keywords, CompletionKeywords.afterInsertTarget)
        if accept("PARTITION") {
            offer(.nothing)
            skipParentheses()
            offer(.keywords, CompletionKeywords.afterInsertTarget.filter { $0 != "PARTITION" })
        }
        if word == "(", !opensQuery(at: index) {
            blocks[block].insertColumns = readNames(openers: ["SELECT", "WITH"]) { (names: [String]) -> CompletionPosition.Slot in
                .column(.insertColumn, listed: names)
            }
            offer(.keywords, CompletionKeywords.afterInsertColumns)
        }
        let query = readInsertedRows(block, target: target)
        readInsertTail(block, after: query)
    }

    /// VALUES, SET, or a query, whose block is returned.
    private mutating func readInsertedRows(_ block: Int, target: [String]) -> Int? {
        switch word {
        case "VALUES", "VALUE":
            readInsertValues(block)
            offer(.keywords, CompletionKeywords.afterInsertRows)
            readRowAlias(block, target: target)
        case "SET":
            next()
            readAssignments(block, followers: CompletionKeywords.insertTail)
            readRowAlias(block, target: target)
        default:
            guard word == "WITH" || startsQueryTerm else { return nil }
            let outerTail = queryTail
            queryTail = (depth, CompletionKeywords.insertTail)
            // The query does not see the table written to.
            let query = openBlock(.select, nesting: .derivedTable, parent: block)
            readQuery(query)
            closeBlock(query)
            queryTail = outerTail
            return query
        }
        return nil
    }

    /// `VALUES (…), (…)`: each value is compared, in effect, with the column listed at its place.
    private mutating func readInsertValues(_ block: Int) {
        next()
        offer(.keywords, ["ROW"])
        let columns = blocks[block].insertColumns ?? []
        repeat {
            accept("ROW")
            offer(.nothing)
            readParentheses { (reader: inout SyntaxReader) -> Void in
                var position = 0
                while true {
                    var context = ExpressionContext(clause: .values, block: block)
                    context.startsItem = false
                    if columns.indices.contains(position) {
                        context.comparedWith = [columns[position]]
                        context.isEquality = true
                    }
                    reader.readExpression(context)
                    if reader.accept(",") {
                        position += 1
                    } else if reader.atEnd || reader.word == ")" || reader.endsParentheses {
                        return
                    } else {
                        reader.skipAnything()
                    }
                }
            }
        } while accept(",")
    }

    /// `VALUES (…) AS new (x, y)`: the row written, as ON DUPLICATE KEY UPDATE names it.
    private mutating func readRowAlias(_ block: Int, target: [String]) {
        guard word == "AS" else { return }
        let start = index
        next()
        offer(.nothing)
        guard source.isAliasAfterAs(at: index) else { return }
        let alias = source.name(at: index)
        next()
        let columns: [String]? = word == "(" ? readNames { _ in .nothing } : nil
        blocks[block].sources.append(SQLOutline.Source(kind: .table(path: target), alias: alias, columnAliases: columns,
                                                       range: range(from: start), isJoined: false))
        offer(.keywords, CompletionKeywords.insertTail)
    }

    private mutating func readInsertTail(_ block: Int, after query: Int?) {
        if word == "ON" {
            let start = index
            if acceptPhrase(CompletionKeywords.onDuplicateKey) != nil {
                let values = query.flatMap { openValuesBlock(block, query: $0, from: start) } ?? block
                readAssignments(block, valuesIn: values, followers: ["RETURNING"])
                if values != block { closeBlock(values) }
            }
        }
        readReturning(block)
    }

    /// The block of the values after INSERT … SELECT … ON DUPLICATE KEY UPDATE: they see the table written to and, unless
    /// the query groups or unites rows, the tables it reads, all alike.
    private mutating func openValuesBlock(_ block: Int, query: Int, from start: Int) -> Int? {
        let isUnion = blocks[query...].contains { (other: SQLOutline.Block) -> Bool in
            if case .setOperationBranch(first: query) = other.nesting { return true }
            return false
        }
        guard !isUnion, !groupedBlocks.contains(query) else { return nil }
        let values = openBlock(.other, nesting: .derivedTable, parent: block)
        let end = source.lexer.units.count
        blocks[values].range = min(source.start(of: start), end)..<end
        blocks[values].sources = blocks[block].sources + blocks[query].sources
        return values
    }

    mutating func readReturning(_ block: Int) {
        guard accept("RETURNING") else { return }
        var context = ExpressionContext(clause: .returning, block: block)
        context.followers = ["AS"]
        repeat { readOutput(block, context) } while accept(",")
    }

    // MARK: Assignments

    /// `a = 1, t.b = c` after SET or ON DUPLICATE KEY UPDATE.
    mutating func readAssignments(_ block: Int, valuesIn values: Int? = nil, followers: [String]) {
        var names: [String] = []
        repeat {
            offer(.column(.setTarget, listed: names), block: values == nil ? nil : block)
            var context = ExpressionContext(clause: .set, block: values ?? block)
            context.startsItem = false
            context.followers = followers
            if isName {
                let path = readPath(of: .column)
                if path.isComplete {
                    if let last = path.parts.last { names.append(last) }
                    context.comparedWith = path.parts
                    context.isEquality = true
                }
            }
            offer(.nothing)
            guard accept("=") || accept(":=") else { continue }
            readExpression(context)
        } while accept(",")
    }

    // MARK: UPDATE

    mutating func readUpdate(_ block: Int) {
        blocks[block].verb = .update
        next()
        var list = SourceList(followers: CompletionKeywords.afterUpdateSource)
        list.role = .target
        list.openers = CompletionKeywords.updatePrefixes
        while CompletionKeywords.insertModifierWords.contains(word) {
            next()
            list.openers = []
        }
        readSources(block, list)
        if accept("SET") { readAssignments(block, followers: CompletionKeywords.afterAssignment) }
        readChangeClauses(block)
    }

    /// WHERE, ORDER BY, LIMIT and RETURNING of an UPDATE or DELETE.
    private mutating func readChangeClauses(_ block: Int) {
        let returning: [String] = blocks[block].verb == .delete ? ["RETURNING"] : []
        while !atEnd {
            switch word {
            case "WHERE":
                readCondition(.where, block, followers: CompletionKeywords.afterChangeWhere + returning)
            case "ORDER":
                readOrderBy(block, followers: ["LIMIT"] + returning)
            case "LIMIT":
                readLimit(followers: returning)
            case "RETURNING":
                readReturning(block)
            case "SET":
                next()
                readAssignments(block, followers: CompletionKeywords.afterAssignment)
            default:
                if word == ";" || startsStatement { return }
                if startsJoin {
                    readJoins(block, SourceList(followers: CompletionKeywords.afterUpdateSource))
                } else if word == ")" {
                    next()
                } else {
                    readUnknown(block, followers: CompletionKeywords.afterAssignment)
                }
            }
        }
    }

    // MARK: DELETE

    mutating func readDelete(_ block: Int) {
        blocks[block].verb = .delete
        next()
        offer(.keywords, CompletionKeywords.deletePrefixes)
        while CompletionKeywords.insertModifierWords.contains(word) {
            next()
            offer(.keywords, ["FROM"])
        }
        var list = SourceList(followers: CompletionKeywords.afterDeleteSource)
        list.role = .target
        // `DELETE a, b.* FROM …`: names of the sources that follow.
        if word != "FROM", isName {
            readDeleteTargets(followers: ["FROM"])
            list.role = .from
        }
        guard accept("FROM") else { return }
        // `DELETE FROM a, b USING …`: likewise.
        if usesUsing {
            readDeleteTargets(followers: ["USING"])
            accept("USING")
            list.role = .from
        }
        if list.role == .from { list.followers = CompletionKeywords.joinPhrases + list.followers.filter { $0 != "USING" } }
        readSources(block, list)
        readChangeClauses(block)
    }

    private mutating func readDeleteTargets(followers: [String]) {
        repeat {
            offer(.table(.target))
            guard isName else { return }
            _ = readPath(of: .table(.target))
            accept("*")
            offer(.keywords, followers)
        } while accept(",")
    }

    /// USING follows the targets here, as in `DELETE FROM a, b.* USING …`.
    private var usesUsing: Bool {
        var position = index
        while source.isName(at: position) || [",", ".", "*"].contains(source.word(at: position)) { position += 1 }
        return source.word(at: position) == "USING"
    }

    // MARK: LOAD DATA

    mutating func readLoad(_ block: Int) {
        next()
        offer(.keywords, ["DATA", "XML"])
        next()
        offer(.keywords, CompletionKeywords.loadClauses.texts)
        while !atEnd, word != ";" {
            if word == "(" {
                blocks[block].insertColumns = readNames { (names: [String]) -> CompletionPosition.Slot in .column(.insertColumn, listed: names) }
                offer(.keywords, ["SET"])
                continue
            }
            switch acceptPhrase(CompletionKeywords.loadClauses) {
            case "INTO TABLE":
                readTable(block, role: .target)
                offer(.keywords, CompletionKeywords.loadClauses.texts)
            case "SET":
                readAssignments(block, followers: [])
                return
            case "CHARACTER SET":
                readCharacterSet()
            case nil:
                skipAnything()
                offer(.keywords, CompletionKeywords.loadClauses.texts)
            default:
                offer(.nothing)
            }
        }
    }
}

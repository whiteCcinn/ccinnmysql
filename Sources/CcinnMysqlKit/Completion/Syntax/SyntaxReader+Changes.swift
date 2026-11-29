import Foundation

/// INSERT, REPLACE, UPDATE, DELETE, LOAD DATA.
extension SyntaxReader {
    // MARK: INSERT

    mutating func readInsert(_ block: Int, verb: SQLOutline.Verb) {
        blocks[block].verb = verb
        next()
        offer(.keywords, verb == .replace ? CompletionKeywords.replacePrefixes : CompletionKeywords.insertPrefixes)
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
            offer(.keywords, insertTail(block, after: CompletionKeywords.afterInsertRows))
            readRowAlias(block, target: target)
        case "SET":
            next()
            readAssignments(block, followers: insertTail(block, after: CompletionKeywords.afterInsertRows))
            readRowAlias(block, target: target)
        default:
            guard word == "WITH" || startsQueryTerm else { return nil }
            let outerTail = queryTail
            queryTail = (depth, insertTail(block, after: CompletionKeywords.insertTail))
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

    /// REPLACE has no rows to update.
    private func insertTail(_ block: Int, after keywords: [String]) -> [String] {
        blocks[block].verb == .replace ? keywords.filter { $0 == "RETURNING" } : keywords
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
        if accept("SET") { readAssignments(block, followers: changeClauses(block, CompletionKeywords.afterAssignment)) }
        readChangeClauses(block)
    }

    /// Rows of several tables have no order and no limit.
    private func changeClauses(_ block: Int, _ keywords: [String]) -> [String] {
        let isSimple = blocks[block].sources.count == 1 && !multiTableDeletes.contains(block)
        return isSimple ? keywords : keywords.filter { $0 == "WHERE" }
    }

    /// WHERE, ORDER BY, LIMIT and RETURNING of an UPDATE or DELETE.
    private mutating func readChangeClauses(_ block: Int) {
        let returning: [String] = blocks[block].verb == .delete ? ["RETURNING"] : []
        while !atEnd {
            switch word {
            case "WHERE":
                readCondition(.where, block, followers: changeClauses(block, CompletionKeywords.afterChangeWhere + returning))
            case "ORDER":
                readOrderBy(block, followers: changeClauses(block, ["LIMIT"] + returning))
            case "LIMIT":
                readLimit(followers: changeClauses(block, returning))
            case "RETURNING":
                readReturning(block)
            case "SET":
                next()
                readAssignments(block, followers: changeClauses(block, CompletionKeywords.afterAssignment))
            default:
                if word == ";" || startsStatement { return }
                if startsJoin {
                    readJoins(block, SourceList(followers: CompletionKeywords.afterUpdateSource))
                } else if word == ")" {
                    next()
                } else {
                    readUnknown(block, followers: changeClauses(block, CompletionKeywords.afterAssignment))
                }
            }
        }
    }

    // MARK: DELETE

    mutating func readDelete(_ block: Int) {
        blocks[block].verb = .delete
        next()
        offer(.table(.source), CompletionKeywords.deletePrefixes)
        while CompletionKeywords.insertModifierWords.contains(word) {
            next()
            offer(.table(.source), ["FROM"])
        }
        // `DELETE a, b.* FROM …`: names of the sources that follow.
        if word != "FROM", isName {
            multiTableDeletes.insert(block)
            readDeleteTargets(.source, followers: ["FROM"])
            guard accept("FROM") else { return }
            readSources(block, SourceList(followers: CompletionKeywords.joinPhrases + ["WHERE"]))
        } else {
            guard accept("FROM") else { return }
            if namesDeleteTargets { readDeleteUsing(block) } else { readDeleteTable(block) }
        }
        readChangeClauses(block)
    }

    /// `DELETE FROM t [AS x] [PARTITION (p)]`.
    private mutating func readDeleteTable(_ block: Int) {
        var list = SourceList(followers: CompletionKeywords.afterDeleteSource)
        list.role = .target
        list.isDeletedFrom = true
        readSources(block, list)
    }

    /// `DELETE FROM a, b.* USING …`: names of the sources that follow.
    private mutating func readDeleteUsing(_ block: Int) {
        multiTableDeletes.insert(block)
        readDeleteTargets(.target, followers: ["USING"])
        guard accept("USING") else { return }
        readSources(block, SourceList(followers: CompletionKeywords.joinPhrases + ["WHERE"]))
    }

    private mutating func readDeleteTargets(_ role: CompletionPosition.TableRole, followers: [String]) {
        repeat {
            offer(.table(role))
            guard isName else { return }
            _ = readPath(of: .table(role))
            accept("*")
            offer(.keywords, followers)
        } while accept(",")
    }

    /// Several targets follow, or one before USING, as in `DELETE FROM a, b.* USING …`.
    private var namesDeleteTargets: Bool {
        var position = index
        while source.isName(at: position) || source.word(at: position) == "." { position += 1 }
        return position > index && [",", "*", "USING"].contains(source.word(at: position))
    }

    // MARK: LOAD DATA

    mutating func readLoad(_ block: Int) {
        next()
        offer(.keywords, ["DATA", "XML"])
        next()
        offer(.keywords, CompletionKeywords.loadPrefixes.texts)
        if let prefix = acceptPhrase(CompletionKeywords.loadPrefixes), prefix != "INFILE" {
            offer(.keywords, prefix == "LOCAL" ? ["INFILE"] : ["LOCAL", "INFILE"])
            if prefix != "LOCAL", accept("LOCAL") { offer(.keywords, ["INFILE"]) }
            accept("INFILE")
        }
        offer(.nothing)
        if source.isString(at: index) { next() }
        offer(.keywords, ["INTO TABLE", "REPLACE", "IGNORE"])
        if accept("REPLACE") || accept("IGNORE") { offer(.keywords, ["INTO TABLE"]) }
        guard acceptPhrase(CompletionKeywords.intoTable) != nil, readTable(block, role: .target) != nil else { return }
        let rest: [String] = ["IGNORE 1 LINES", "SET"]
        offer(.keywords, ["PARTITION"] + CompletionKeywords.rowFormatOptions.texts.filter { $0.hasPrefix("CHAR") } + CompletionKeywords.rowFormatStarts + rest)
        if accept("PARTITION") {
            offer(.nothing)
            skipParentheses()
        }
        readRowFormat(followers: rest)
        if accept("IGNORE") {
            offer(.nothing)
            next()
            offer(.keywords, ["LINES", "ROWS"])
            next()
            offer(.keywords, ["SET"])
        }
        if word == "(" {
            blocks[block].insertColumns = readNames { (names: [String]) -> CompletionPosition.Slot in .column(.insertColumn, listed: names) }
            offer(.keywords, ["SET"])
        }
        if accept("SET") { readAssignments(block, followers: []) }
    }
}

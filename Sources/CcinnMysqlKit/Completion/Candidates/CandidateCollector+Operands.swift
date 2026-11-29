import Foundation
import MySQLKit

/// What an expression's operand can be: columns, values, aliases, functions, join conditions.
extension CandidateCollector {
    /// As many columns as one list considers.
    private static let maxColumns = 20_000

    mutating func addOperand(_ operand: CompletionPosition.Operand, isJoinCondition: Bool) {
        if operand.ordersSetOperation {
            addResultNames()
            return
        }
        let limit = operand.clause == .on ? context.cursor : nil
        let names = ScopeNames(scope.visibleSources(of: context.position.block, before: limit), in: context)
        if isJoinCondition { addJoinConditions(names) }
        let comparison = operand.comparedWith.flatMap { names.resolve($0) }
            .map { ColumnComparison(source: $0.source, column: $0.column, schema: schema) }
        if let comparison, operand.isEquality { addValues(of: comparison) }
        addOutputs(operand, names)
        addColumns(operand, names, comparison)
        addDefinedColumns()
        let hasColumns = hasColumnsOrSnippets
        if operand.clause != .values || context.isWidened { addQualifiers(names.sources) }
        addUnscopedColumns()
        addFunctions(operand.clause)
        if context.isWidened { addWidenedTables() }
        if hasColumns, isJoinCondition || opensSoftly(operand) { autoOpen = .softly }
    }

    private func opensSoftly(_ operand: CompletionPosition.Operand) -> Bool {
        guard operand.startsItem else { return false }
        switch operand.clause {
        case .where, .having, .on, .groupBy, .orderBy, .select: return true
        case .from, .using, .window, .limit, .set, .values, .returning, .call, .other: return false
        }
    }

    // MARK: Columns

    private mutating func addColumns(_ operand: CompletionPosition.Operand, _ names: ScopeNames, _ comparison: ColumnComparison?) {
        let joined = operand.clause == .on ? names.sources.lastIndex { $0.level == 0 } : nil
        let grouped = operand.clause == .groupBy ? groupedColumns(names) : []
        let listed = Set(operand.listed.compactMap { names.resolve($0).map { Place(source: $0.source, key: $0.column.key) } })
        let dropsListed = operand.clause == .groupBy || operand.clause == .orderBy
        var total = 0
        for (index, source) in names.sources.enumerated() where total < Self.maxColumns {
            for column in source.columns.list where total < Self.maxColumns && !names.merged.hides(column.key, ofSource: index) {
                let place = Place(source: index, key: column.key)
                let isListed = listed.contains(place)
                if grouped.contains(place) || (isListed && dropsListed) || names.isHidden(column.key, ofSource: index) { continue }
                var relevance = comparison?.relevance(of: column, ofSource: index) ?? baseRelevance(of: source, isJoined: index == joined)
                if operand.clause == .values { relevance = CompletionRelevance.unlikely }
                if isListed || isSelf(column, index, comparison, operand) { relevance -= 50 }
                add(CompletionItem(column: column.name, info: column.info, source: names.display(ofSource: index),
                                   insertText: names.written(column, ofSource: index), relevance: relevance))
                total += 1
            }
        }
    }

    private struct Place: Hashable {
        let source: Int
        let key: String
    }

    private func baseRelevance(of source: ScopeSource, isJoined: Bool) -> Int {
        if source.level > 0 { return max(CompletionRelevance.outerColumn - 10 * source.level, CompletionRelevance.unscopedColumn + 1) }
        return isJoined ? CompletionRelevance.joinedColumn : CompletionRelevance.column
    }

    /// `a = a` says nothing, except in SET.
    private func isSelf(_ column: ScopeColumn, _ index: Int, _ comparison: ColumnComparison?, _ operand: CompletionPosition.Operand) -> Bool {
        guard let comparison, operand.clause != .set else { return false }
        return comparison.source == index && comparison.column.key == column.key
    }

    /// `CREATE TABLE t (a INT, CHECK (|`.
    mutating func addDefinedColumns(except listed: Set<String> = []) {
        for name in context.block?.definedColumns ?? [] where !listed.contains(name.lowercased()) {
            add(CompletionItem(column: name, info: nil, source: nil, insertText: context.written(name), relevance: CompletionRelevance.column))
        }
    }

    /// Before there is a FROM: the columns of every loaded table of the current database, once two letters are typed.
    private mutating func addUnscopedColumns() {
        guard let block = context.block, block.verb == .select, block.sources.isEmpty, let index = schema.currentIndex else { return }
        for entry in index.columnDirectory(schema.columnsByTable).entries {
            var part = CompletionPart(entry.columns, relevance: CompletionRelevance.unscopedColumn)
            part.minimumPrefix = 2
            // A word typed in full is not replaced by a column of a table nobody has named.
            part.bestMatch = .prefix
            part.finish = quoting
            parts.append(part)
        }
    }

    /// `… UNION … ORDER BY |`: the names of the result, which are those of the first query.
    private mutating func addResultNames() {
        let first = scope.firstBranch(of: context.position.block)
        for column in ScopeColumns(scope.outputColumns(of: first)).list {
            add(CompletionItem(column: column.name, info: column.info, source: nil, insertText: context.written(column.name),
                               relevance: CompletionRelevance.column))
        }
        if hasColumnsOrSnippets { autoOpen = .softly }
    }

    // MARK: Values

    private mutating func addValues(of comparison: ColumnComparison) {
        for value in comparison.values.prefix(1_000) {
            let literal = SQLText.literal(value, noBackslashEscapes: !context.lexer.backslashEscapes)
            let length = literal.utf16.count
            // Typed letters match the value, not its quotes.
            add(CompletionItem(kind: .value, label: literal, insertText: literal, detail: comparison.column.name, relevance: CompletionRelevance.value),
                matching: min(1, length)..<max(1, length - 1))
        }
    }

    // MARK: Outputs

    /// What the SELECT list says: its aliases, and for GROUP BY its columns.
    private mutating func addOutputs(_ operand: CompletionPosition.Operand, _ names: ScopeNames) {
        guard let block = context.block else { return }
        switch operand.clause {
        case .groupBy:
            addGroupedOutputs(block, operand, names)
        case .orderBy, .having:
            for output in block.outputs {
                guard let alias = output.alias, !isListed([alias], in: operand) else { continue }
                addOutputAlias(alias, relevance: CompletionRelevance.outputAlias)
            }
        case .select, .from, .on, .using, .where, .window, .limit, .set, .values, .returning, .call, .other:
            break
        }
    }

    private mutating func addOutputAlias(_ alias: String, relevance: Int) {
        add(CompletionItem(kind: .alias, label: alias, insertText: context.written(alias), detail: "output", relevance: relevance))
    }

    private func isListed(_ path: [String], in operand: CompletionPosition.Operand) -> Bool {
        operand.listed.contains { listed in
            listed.count == path.count && zip(listed, path).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
        }
    }

    private mutating func addGroupedOutputs(_ block: SQLOutline.Block, _ operand: CompletionPosition.Operand, _ names: ScopeNames) {
        var texts: [String] = []
        var isWhole = operand.listed.isEmpty
        var items: [CompletionItem] = []
        for output in block.outputs {
            let relevance = max(CompletionRelevance.groupedOutput - items.count, CompletionRelevance.column + 1)
            switch output.value {
            case .star:
                isWhole = false
            case let .column(path):
                texts.append(context.qualified(path))
                guard let name = path.last, !isListed(path, in: operand) else { continue }
                let resolved = names.resolve(path)
                let source = resolved.flatMap { names.display(ofSource: $0.source) }
                items.append(CompletionItem(column: resolved?.column.name ?? name, info: resolved?.column.info, source: source,
                                            insertText: context.qualified(path), relevance: relevance))
            case .expression(hasAggregate: true):
                continue
            case .expression:
                if let alias = output.alias {
                    texts.append(context.written(alias))
                    guard !isListed([alias], in: operand) else { continue }
                    items.append(CompletionItem(kind: .alias, label: alias, insertText: context.written(alias), detail: "output", relevance: relevance))
                } else if let text = sourceText(of: output) {
                    texts.append(text)
                } else {
                    isWhole = false
                }
            }
        }
        if isWhole, texts.count >= 2 {
            addList(texts, detail: "all \(texts.count) of the SELECT list")
        }
        for item in items { add(item) }
    }

    /// An expression of the SELECT list, short enough to repeat.
    private func sourceText(of output: SQLOutline.Output) -> String? {
        guard !output.range.isEmpty, output.range.count <= 120 else { return nil }
        let text = context.lexer.text(in: output.range)
        return text.contains(where: \.isNewline) ? text.split(whereSeparator: \.isWhitespace).joined(separator: " ") : text
    }

    /// The columns of the SELECT list, which `addGroupedOutputs` lists.
    private func groupedColumns(_ names: ScopeNames) -> Set<Place> {
        var places = Set<Place>()
        for output in context.block?.outputs ?? [] {
            guard case let .column(path) = output.value, let resolved = names.resolve(path) else { continue }
            places.insert(Place(source: resolved.source, key: resolved.column.key))
        }
        return places
    }

    /// Several names at once, offered only before one is typed.
    mutating func addList(_ names: [String], detail: String) {
        let text = names.joined(separator: ", ")
        add(CompletionItem(kind: .snippet, label: Self.shortened(text), insertText: text, detail: detail,
                           documentation: Self.shortened(text, to: 400), relevance: CompletionRelevance.wholeClause), matching: 0..<0)
    }

    private static func shortened(_ text: String, to length: Int = 60) -> String {
        text.count <= length ? text : text.prefix(length - 1) + "…"
    }

    // MARK: Qualifiers

    /// Aliases and tables of the visible sources, to be qualified with.
    mutating func addQualifiers(_ sources: [ScopeSource]) {
        var seen = Set<String>()
        for source in sources {
            guard let qualifier = source.qualifier, seen.insert(qualifier.lowercased()).inserted else { continue }
            let table = source.outline.alias == nil ? nil : source.tableName
            let detail = source.outline.alias == nil ? "table" : table.map { "alias of \($0)" } ?? "alias"
            add(CompletionItem(kind: .alias, label: qualifier, insertText: context.written(qualifier), detail: detail,
                               relevance: max(CompletionRelevance.qualifier - 10 * source.level, CompletionRelevance.function + 20)))
        }
    }

    // MARK: Functions

    /// How a function goes in: in the statement's letter case, with parentheses unless they follow.
    var functionFinish: CompletionPart.Finish {
        let isCall = context.isFollowedByCall
        return { [letterCase] (item: CompletionItem, typed: String) -> CompletionItem in
            let item = isCall ? FunctionItems.name(of: item) : item
            guard letterCase.functions.isLower(typed: typed) else { return item }
            return item.with(label: item.label.lowercased(), insertText: item.insertText.lowercased())
        }
    }

    private mutating func addFunctions(_ clause: CompletionPosition.Clause) {
        add(FunctionItems.others, relevance: CompletionRelevance.function, finish: functionFinish)
        // The server takes aggregates and window functions only where the rows have been collected.
        let takesAggregates: Bool
        let takesWindows: Bool
        switch clause {
        case .select, .orderBy: (takesAggregates, takesWindows) = (true, true)
        case .having, .window, .returning, .other: (takesAggregates, takesWindows) = (true, false)
        case .from, .on, .using, .where, .groupBy, .limit, .set, .values, .call: (takesAggregates, takesWindows) = (false, false)
        }
        if takesAggregates || context.isWidened {
            add(FunctionItems.aggregates, relevance: CompletionRelevance.aggregate, isExtra: !takesAggregates, finish: functionFinish)
        }
        if takesWindows || context.isWidened {
            add(FunctionItems.windows, relevance: CompletionRelevance.windowFunction, isExtra: !takesWindows, finish: functionFinish)
        }
        if let index = schema.currentIndex { addStoredFunctions(index) }
    }

    mutating func addStoredFunctions(_ index: SchemaIndex) {
        let isCall = context.isFollowedByCall
        add(index.functions, relevance: CompletionRelevance.storedFunction, finish: { [context] (item: CompletionItem, _: String) -> CompletionItem in
            let name = item.with(insertText: context.written(item.label))
            return isCall ? name : FunctionItems.call(of: name, takesArguments: true)
        })
    }

    private mutating func addWidenedTables() {
        let writer = TableWriter(context: context, taken: nil)
        if let index = schema.currentIndex {
            add(index.tables, relevance: CompletionRelevance.widened, isExtra: true)
            add(index.views, relevance: CompletionRelevance.widened, isExtra: true)
        }
        addQualifiedTables(.from, relevance: CompletionRelevance.widened, writer, isExtra: true)
    }

    // MARK: Join conditions

    /// `JOIN customers c ON |`: how it joins the sources before it, nearest first among the equally certain.
    private mutating func addJoinConditions(_ names: ScopeNames) {
        let own = names.sources.indices.filter { names.sources[$0].level == 0 }
        guard let joined = own.last, let qualifier = names.qualifier(ofSource: joined) else { return }
        let finder = JoinConditions(schema: schema)
        for index in own.dropLast().reversed().prefix(JoinConditions.maxSources) {
            guard let other = names.qualifier(ofSource: index) else { continue }
            for condition in finder.conditions(joining: names.sources[joined], to: names.sources[index]) {
                let pairs = condition.pairs.map { (pair: JoinCondition.Pair) -> String in
                    "\(qualifier).\(context.written(pair.joined)) = \(other).\(context.written(pair.source))"
                }
                let text = pairs.joined(separator: " \(letterCase.keyword("AND")) ")
                add(CompletionItem(kind: .snippet, label: text, insertText: text,
                                   detail: condition.confidence >= 100 ? "foreign key" : "relationship",
                                   relevance: CompletionRelevance.wholeClause + condition.confidence))
            }
        }
    }
}

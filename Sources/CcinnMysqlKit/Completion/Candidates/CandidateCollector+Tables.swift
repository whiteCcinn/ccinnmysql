import Foundation
import MySQLKit

/// Tables, databases and procedures.
extension CandidateCollector {
    // MARK: Tables

    mutating func addTables(_ role: CompletionPosition.TableRole) {
        if role == .source { return addSourceNames() }
        // `FROM (|`: more often a query than a table, so the list waits for a letter.
        autoOpen = opensQuery ? .whenTyping : .immediately
        let writer = tableWriter(role)
        let finish: CompletionPart.Finish = { (item: CompletionItem, _: String) -> CompletionItem in writer.written(item) }
        if role == .from || role == .join { addCommonTables(writer) }
        var boosts = TableBoosts()
        switch role {
        case .from: boosts = boostsForSelectedColumns()
        case .join: boosts = addJoins()
        case .target, .base, .view, .source: break
        }
        if let index = schema.currentIndex {
            if role != .view {
                add(index.tables, relevance: CompletionRelevance.table, boosts: boosts.positions(in: index.tables), finish: finish)
            }
            if role != .base {
                add(index.views, relevance: CompletionRelevance.table, boosts: boosts.positions(in: index.views), finish: finish)
            }
        } else if let current = schema.currentDatabase {
            scope.needsDatabase(current)
        }
        addDatabases(qualifying: true)
        addQualifiedTables(role, relevance: CompletionRelevance.qualifiedTable, writer)
        // Once a few letters say so: they are rarer than tables.
        if role == .from || role == .join { add(FunctionItems.tables, relevance: CompletionRelevance.function, minimumPrefix: 2, finish: functionFinish) }
    }

    /// The tables the query reads, and no other: by the only name each has there, its alias or its own.
    private mutating func addSourceNames() {
        for source in tablesOfBlock {
            guard let name = source.qualifier else { continue }
            add(CompletionItem(kind: .alias, label: name, insertText: context.written(name), detail: source.alias.map { _ in "alias" } ?? "table",
                               relevance: CompletionRelevance.table))
        }
        // `DELETE |` takes a keyword just as well.
        autoOpen = context.position.keywords.isEmpty && !tablesOfBlock.isEmpty ? .immediately : .whenTyping
    }

    /// `DELETE shop.| FROM shop.orders`: those of `database`.
    mutating func addSourceMembers(of database: String) {
        for source in tablesOfBlock {
            guard case let .table(path) = source.kind, path.count == 2, let name = path.last,
                  path[0].caseInsensitiveCompare(database) == .orderedSame else { continue }
            add(CompletionItem(kind: .table, label: name, insertText: context.written(name), detail: "table", relevance: CompletionRelevance.table))
        }
    }

    /// The sources of the position's block that are no derived tables: what can be locked or deleted from.
    private var tablesOfBlock: [SQLOutline.Source] {
        scope.visibleOutlineSources(of: context.position.block).filter { $0.level == 0 }.map(\.source).filter { source in
            if case .table = source.kind { return true }
            return false
        }
    }

    private var opensQuery: Bool { context.position.keywords.first == "SELECT" && context.position.slot != .explainTarget }

    private mutating func addCommonTables(_ writer: TableWriter) {
        for table in scope.visibleCommonTables(in: context.position.block) {
            let item = CompletionItem(kind: .table, label: table.name, insertText: context.written(table.name), detail: "CTE",
                                      relevance: CompletionRelevance.commonTable)
            add(writer.written(item))
        }
    }

    /// The tables of the other loaded databases, with their databases.
    mutating func addQualifiedTables(_ role: CompletionPosition.TableRole, relevance: Int, _ writer: TableWriter, isExtra: Bool = false) {
        let current = schema.currentDatabase?.lowercased()
        let minimumPrefix = context.isWidened || current == nil ? 0 : 3
        for (key, index) in schema.indexes.sorted(by: { $0.key < $1.key }) where key != current {
            let isSystem = SchemaInfo.systemSchemas.contains(key)
            for segment in Self.segments(of: index, role) {
                var part = CompletionPart(segment, relevance: isSystem ? relevance - 1 : relevance)
                part.minimumPrefix = minimumPrefix
                part.bestMatch = .laterWord
                part.isExtra = isExtra
                part.labelPrefix = index.database + "."
                part.finish = { (item: CompletionItem, _: String) -> CompletionItem in writer.written(item, in: index.database) }
                parts.append(part)
            }
        }
    }

    /// The tables and views of `index` that can stand as `role`.
    static func segments(of index: SchemaIndex, _ role: CompletionPosition.TableRole) -> [CompletionSegment] {
        switch role {
        case .view: [index.views]
        case .base: [index.tables]
        case .from, .join, .target, .source: [index.tables, index.views]
        }
    }

    // MARK: Aliases

    /// How a listed table goes in: quoted, qualified, with an alias if tables get one here.
    struct TableWriter: Sendable {
        let context: CompletionContext
        /// The names an alias must not repeat; `nil` where tables get none.
        let taken: Set<String>?

        func written(_ item: CompletionItem, in database: String? = nil) -> CompletionItem {
            guard database != nil || taken != nil || context.isQuoted else { return item }
            var text = context.qualified([database, item.label].compactMap { $0 })
            if let taken { text += " " + TableAliases.alias(for: item.label, taken: taken) }
            return item.with(label: database.map { $0 + "." + item.label }, insertText: text)
        }
    }

    func tableWriter(_ role: CompletionPosition.TableRole) -> TableWriter {
        let addsAliases = context.options.addsTableAliases && (role == .from || role == .join) && acceptsAlias
        return TableWriter(context: context, taken: addsAliases ? takenNames : nil)
    }

    /// The grammar takes an alias right after the name, and there is none yet.
    private var acceptsAlias: Bool {
        if sourceAtCursor?.alias != nil || followsWord(in: ["TABLE", "OF"]) { return false }
        guard let next = context.nextToken else { return true }
        switch next.kind {
        case .identifier, .quotedIdentifier, .string:
            return false
        case .keyword:
            // A word that may be a name is taken for an alias.
            let word = context.lexer.text(of: next).uppercased()
            return SQLKeywords.reserved.contains(word) && !["AS", "ON", "USING", "PARTITION"].contains(word)
        case .punctuation:
            return !context.isPunctuation(next, 0x2E) && !context.isPunctuation(next, 0x28)
        case .number, .comment, .executableComment, .operator, .variable:
            return true
        }
    }

    /// `TABLE orders`, `FOR UPDATE OF orders`: no alias goes with these.
    private func followsWord(in words: Set<String>) -> Bool {
        let index = context.tokenIndex(at: context.cursor) - 1
        guard context.tokens.indices.contains(index), CompletionEngine.isName(context.tokens[index]) else { return false }
        return words.contains(context.lexer.text(of: context.tokens[index]).uppercased())
    }

    /// The source whose name is being completed.
    private var sourceAtCursor: SQLOutline.Source? {
        context.block?.sources.first { $0.range.lowerBound <= context.cursor && context.cursor < $0.range.upperBound }
    }

    /// The names a new source must not repeat, lower-cased.
    private var takenNames: Set<String> {
        var names = Set<String>()
        let atCursor = sourceAtCursor
        for visible in scope.visibleOutlineSources(of: context.position.block) where visible.source != atCursor {
            if let qualifier = visible.source.qualifier { names.insert(qualifier.lowercased()) }
        }
        for table in scope.visibleCommonTables(in: context.position.block) { names.insert(table.name.lowercased()) }
        return names
    }

    /// `FROM orders |`: the alias people write, so the letters typed for it are not taken for a keyword.
    mutating func addAlias(for path: [String]) {
        guard let table = path.last else { return }
        let alias = TableAliases.alias(for: table, taken: takenNames)
        add(CompletionItem(kind: .alias, label: alias, insertText: context.written(alias), detail: "alias of \(table)",
                           relevance: CompletionRelevance.unlikely))
    }

    // MARK: What fits the statement

    /// Relevance added to tables of the current database, by lower-cased name.
    struct TableBoosts {
        private(set) var byName: [String: Int] = [:]

        mutating func raise(_ table: String, to relevance: Int) {
            let name = table.lowercased()
            byName[name] = max(byName[name] ?? 0, relevance - CompletionRelevance.table)
        }

        func positions(in segment: CompletionSegment) -> [Int: Int] {
            var result: [Int: Int] = [:]
            for (name, boost) in byName {
                if let index = segment.index(ofLowercased: name) { result[index] = boost }
            }
            return result
        }
    }

    /// So many columns of the SELECT list tell which table it means.
    private static let maxSelectedColumns = 8

    /// `SELECT city, total FROM |`: the tables that have those columns first.
    private func boostsForSelectedColumns() -> TableBoosts {
        var boosts = TableBoosts()
        var names = Set<String>()
        for output in context.block?.outputs ?? [] {
            if case let .column(path) = output.value, let name = path.last, names.count < Self.maxSelectedColumns { names.insert(name.lowercased()) }
        }
        guard !names.isEmpty, let index = schema.currentIndex else { return boosts }
        for entry in index.columnDirectory(schema.columnsByTable).entries {
            let held = names.reduce(0) { $0 + (entry.columns.contains(lowercased: $1) ? 1 : 0) }
            if held > 0 { boosts.raise(entry.table, to: CompletionRelevance.table + 100 * held / names.count) }
        }
        return boosts
    }

    // MARK: Joins

    private static let maxJoins = 60

    /// The joins the schema suggests with the sources so far; the tables that take part, to list them first.
    private mutating func addJoins() -> TableBoosts {
        var boosts = TableBoosts()
        let finder = JoinConditions(schema: schema)
        let accepts = acceptsAlias && takesCondition
        let taken = takenNames
        let atCursor = sourceAtCursor
        let before = (context.block?.sources ?? []).filter { $0 != atCursor && $0.range.upperBound <= context.cursor }
        let sides = JoinSides.ofNextJoin(in: context)
        let sources = before.filter { sides?.contains($0, before: context.cursor) ?? true }
        let usesAliases = context.options.addsTableAliases || before.contains { $0.alias != nil }
        let present = Set(before.compactMap { scope.baseTable(of: $0, in: context.position.block) })
        // The nearest source first: joins usually continue from it.
        for source in sources.reversed().prefix(JoinConditions.maxSources) {
            guard let resolved = resolveForJoin(source), let qualifier = resolved.qualifier else { continue }
            for partner in finder.partners(of: resolved) where own.count < Self.maxJoins {
                let isTrusted = partner.condition.confidence >= JoinCondition.trusted
                if isInCurrentDatabase(partner.table) {
                    boosts.raise(partner.table.table, to: isTrusted ? CompletionRelevance.trustedTable : CompletionRelevance.inferredTable)
                }
                guard accepts else { continue }
                let isRepeated = present.contains(partner.table) && partner.table != resolved.table
                add(join: partner, to: qualifier, isRepeated: isRepeated, usesAliases: usesAliases, taken: taken)
            }
        }
        return boosts
    }

    /// NATURAL and CROSS joins have no condition.
    private var takesCondition: Bool {
        var index = context.tokenIndex(at: context.cursor) - 1
        while context.tokens.indices.contains(index), let word = context.word(of: context.tokens[index]) {
            if word == "NATURAL" || word == "CROSS" { return false }
            guard MergedColumns.joinWords.contains(word) else { break }
            index -= 1
        }
        return true
    }

    /// Relationships need no columns; without any, names do.
    private mutating func resolveForJoin(_ source: SQLOutline.Source) -> ScopeSource? {
        guard let table = scope.baseTable(of: source, in: context.position.block) else { return nil }
        if schema.relationshipsByTable[table]?.isEmpty == false, schema.columnsByTable[table] == nil {
            return ScopeSource(outline: source, level: 0, table: table, columns: .none, isKnown: false)
        }
        return scope.resolve(source, in: context.position.block)
    }

    private func isInCurrentDatabase(_ table: TableKey) -> Bool { schema.currentDatabase?.lowercased() == table.database }

    private mutating func add(join partner: JoinPartner, to source: String, isRepeated: Bool, usesAliases: Bool, taken: Set<String>) {
        let index = schema.indexes[partner.table.database]
        let table = index?.relation(named: partner.table.table)?.name ?? partner.table.table
        let database = isInCurrentDatabase(partner.table) ? nil : index?.database ?? partner.table.database
        let alias = usesAliases || taken.contains(table.lowercased()) ? TableAliases.alias(for: table, taken: taken) : nil
        let names: (String) -> String = { $0 }
        func text(_ written: (String) -> String) -> String {
            let name = [database, table].compactMap { $0.map(written) }.joined(separator: ".")
            let qualifier = alias ?? written(table)
            let pairs = partner.condition.pairs.map { (pair: JoinCondition.Pair) -> String in
                "\(qualifier).\(written(pair.joined)) = \(written(source)).\(written(pair.source))"
            }
            let on = letterCase.keyword("ON")
            let condition = pairs.joined(separator: " \(letterCase.keyword("AND")) ")
            return [name, alias, on, condition].compactMap { $0 }.joined(separator: " ")
        }
        let confidence = partner.condition.confidence
        let isTrusted = confidence >= JoinCondition.trusted
        let relevance = isTrusted ? (isRepeated ? CompletionRelevance.repeatedJoin : CompletionRelevance.trustedJoin) + confidence - JoinCondition.trusted
            : CompletionRelevance.inferredJoin + confidence / 2
        let start = database.map { $0.utf16.count + 1 } ?? 0
        add(CompletionItem(kind: .snippet, label: text(names), insertText: text(CompletionEngine.quoteIfNeeded),
                           detail: confidence >= 100 ? "foreign key" : "relationship", relevance: relevance),
            matching: start..<(start + table.utf16.count))
    }

    // MARK: Databases and routines

    /// `qualifying`: a table or routine follows, so the database goes in with its dot and the list of its objects shows.
    mutating func addDatabases(qualifying: Bool) {
        // Its dot may be there already.
        let qualifying = qualifying && !context.isFollowedByDot
        let items = schema.databases.map { (database: String) -> CompletionItem in
            let name = context.written(database)
            return CompletionItem(kind: .database, label: database, insertText: qualifying ? name + "." : name, detail: "database",
                                  continues: qualifying)
        }
        // Written above as this position needs them.
        add(CompletionSegment(named: items), relevance: CompletionRelevance.database, finish: { (item: CompletionItem, _: String) -> CompletionItem in item })
    }

    mutating func addProcedures() {
        autoOpen = .immediately
        if let index = schema.currentIndex {
            add(index.procedures, relevance: CompletionRelevance.table)
        } else if let current = schema.currentDatabase {
            scope.needsDatabase(current)
        }
        addDatabases(qualifying: true)
    }
}

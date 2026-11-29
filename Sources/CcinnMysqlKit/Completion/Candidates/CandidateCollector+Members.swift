import Foundation
import MySQLKit

/// Positions that take nothing but columns, and names after a dot.
extension CandidateCollector {
    // MARK: Column lists

    mutating func addColumns(_ role: CompletionPosition.ColumnRole, listed: [String]) {
        let listed = Set(listed.map { $0.lowercased() })
        switch role {
        case .insertColumn:
            addInsertColumns(except: listed)
        case .setTarget:
            addSetTargets(except: listed)
        case .using:
            addUsingColumns(except: listed)
        case let .ddl(table):
            addDefinitionColumns(of: table, except: listed)
            return
        }
        if hasColumnsOrSnippets { autoOpen = .softly }
    }

    /// The columns a CREATE TABLE defines, or those the table has.
    private mutating func addDefinitionColumns(of table: [String], except listed: Set<String>) {
        if let block = context.block, !block.definedColumns.isEmpty, !isReference {
            addDefinedColumns(except: listed)
            return
        }
        for column in (scope.columns(ofTable: table) ?? .none).list where !listed.contains(column.key) { addPlain(column, of: table.last) }
    }

    /// `REFERENCES t (|`: columns of another table than the one being defined.
    private var isReference: Bool {
        var index = context.tokenIndex(at: context.cursor) - 1
        // The names listed so far, up to their parenthesis.
        while context.tokens.indices.contains(index), !context.isPunctuation(context.tokens[index], 0x28) {
            guard CompletionEngine.isName(context.tokens[index]) || context.isPunctuation(context.tokens[index], 0x2C) else { return false }
            index -= 1
        }
        index -= 1
        guard path(endingAt: &index, afterDot: false) != nil, context.tokens.indices.contains(index) else { return false }
        return context.word(of: context.tokens[index]) == "REFERENCES"
    }

    private mutating func addPlain(_ column: ScopeColumn, of source: String?) {
        add(CompletionItem(column: column.name, info: column.info, source: source, insertText: context.written(column.name),
                           relevance: CompletionRelevance.column))
    }

    private mutating func addInsertColumns(except listed: Set<String>) {
        guard let target = insertTarget() else { return }
        let columns = target.columns.list.filter { $0.info?.isGenerated != true }
        let insertable = columns.filter { $0.info?.isAutoIncrement != true }
        if listed.isEmpty, insertable.count >= 2 {
            addList(insertable.map { context.written($0.name) }, detail: "all \(insertable.count) columns")
        }
        for column in columns where !listed.contains(column.key) { addPlain(column, of: target.qualifier) }
    }

    /// The table an INSERT writes to.
    private mutating func insertTarget() -> ScopeSource? {
        guard let source = context.block?.sources.first else { return nil }
        return scope.resolve(source, in: context.position.block)
    }

    private mutating func addSetTargets(except listed: Set<String>) {
        if context.block?.verb == .insert || context.block?.verb == .replace {
            guard let target = insertTarget() else { return }
            for column in target.columns.list where !listed.contains(column.key) && column.info?.isGenerated != true {
                addPlain(column, of: target.qualifier)
            }
            return
        }
        let names = ScopeNames(scope.sources(of: context.position.block), in: context)
        var total = 0
        for (index, source) in names.sources.enumerated() where total < Self.maxColumns {
            for column in source.columns.list where column.info?.isGenerated != true && total < Self.maxColumns {
                total += 1
                if listed.contains(column.key), !names.isAmbiguous(column.key, ofSource: index) { continue }
                add(CompletionItem(column: column.name, info: column.info, source: names.display(ofSource: index),
                                   insertText: names.written(column, ofSource: index), relevance: CompletionRelevance.column))
            }
        }
        addQualifiers(names.sources)
    }

    /// The columns the joined table shares with those before it.
    private mutating func addUsingColumns(except listed: Set<String>) {
        let cursor = context.cursor
        let sides = JoinSides.ofCondition(in: context)
        let sources = scope.sources(of: context.position.block) { (source: SQLOutline.Source) -> Bool in
            sides?.contains(source, before: cursor) ?? (source.range.upperBound <= cursor)
        }
        guard let joined = sources.last else { return }
        var seen = Set<ObjectIdentifier>()
        let left = sources.dropLast().filter { !(sides?.isRight($0.outline) ?? false) }
        let earlier = left.map(\.columns).filter { seen.insert(ObjectIdentifier($0)).inserted }
        for column in joined.columns.list where !listed.contains(column.key) {
            guard earlier.contains(where: { $0.column(withKey: column.key) != nil }) else { continue }
            addPlain(column, of: joined.qualifier)
        }
    }

    // MARK: After a dot

    mutating func addMembers(of path: [String], _ member: CompletionPosition.Member) {
        switch member {
        case .table(.source):
            if let database = path.last { addSourceMembers(of: database) }
        case let .table(role):
            guard let database = path.last else { return }
            let writer = tableWriter(role)
            addObjects(of: database, writer) { (index: SchemaIndex) -> [CompletionSegment] in Self.segments(of: index, role) }
        case .procedure:
            guard let database = path.last else { return }
            addObjects(of: database) { (index: SchemaIndex) -> [CompletionSegment] in [index.procedures] }
        case .column:
            addColumnMembers(of: path)
        }
    }

    private mutating func addObjects(of database: String, _ writer: TableWriter? = nil, _ segments: (SchemaIndex) -> [CompletionSegment]) {
        guard let index = schema.indexes[database.lowercased()] else {
            scope.needsDatabase(database)
            return
        }
        for segment in segments(index) {
            guard let writer else {
                add(segment, relevance: CompletionRelevance.table)
                continue
            }
            add(segment, relevance: CompletionRelevance.table, finish: { (item: CompletionItem, _: String) -> CompletionItem in writer.written(item) })
        }
    }

    /// The columns of what `path` names. An alias hides a database and a table of that name; a table of the statement
    /// comes before the tables of a database it shares its name with.
    private mutating func addColumnMembers(of path: [String]) {
        guard let head = path.last else { return }
        let source = scope.visibleOutlineSources(of: context.position.block).first { CompletionScope.names($0.source, path) }
        if let source {
            addMembers(of: scope.resolve(source.source, in: source.block, level: source.level))
            if source.source.alias != nil { return }
        }
        if path.count == 1, schema.isDatabase(head) {
            addObjects(of: head) { (index: SchemaIndex) -> [CompletionSegment] in [index.tables, index.views] }
            if let index = schema.indexes[head.lowercased()] { addStoredFunctions(index) }
            return
        }
        guard source == nil else { return }
        // A table the statement does not read (yet).
        for column in (scope.columns(ofTable: path) ?? .none).list { addPlain(column, of: head) }
    }

    private mutating func addMembers(of source: ScopeSource) {
        let comparison = comparison(with: source)
        for column in source.columns.list {
            let relevance = comparison?.relevance(of: column, ofSource: Self.memberSource) ?? CompletionRelevance.column
            add(CompletionItem(column: column.name, info: column.info, source: source.qualifier,
                               insertText: context.written(column.name), relevance: relevance))
        }
    }

    // MARK: The other side of a comparison

    /// Places of the two sources of `c.id = o.|`.
    private static let memberSource = 0
    private static let otherSource = 1

    /// `c.id = o.|`: the column on the other side, so the one that fits it comes first. Only a qualified one: which
    /// source a plain name belongs to depends on them all.
    private mutating func comparison(with source: ScopeSource) -> ColumnComparison? {
        guard let path = comparedPath(), path.count >= 2, let name = path.last else { return nil }
        let qualifier = Array(path.dropLast())
        guard let other = scope.visibleOutlineSources(of: context.position.block).first(where: { CompletionScope.names($0.source, qualifier) }),
              let column = scope.resolve(other.source, in: other.block, level: other.level).columns.column(named: name) else { return nil }
        let place = other.source == source.outline ? Self.memberSource : Self.otherSource
        return ColumnComparison(source: place, column: column, schema: schema)
    }

    private static let comparisons: Set<String> = ["=", "<=>", "<>", "!=", "<", ">", "<=", ">="]

    /// The name before the comparison that the dotted name at the cursor ends.
    private func comparedPath() -> [String]? {
        var index = context.tokenIndex(at: context.cursor) - 1
        guard let own = path(endingAt: &index, afterDot: true), !own.isEmpty, context.tokens.indices.contains(index) else { return nil }
        let token = context.tokens[index]
        guard token.kind == .operator, Self.comparisons.contains(context.lexer.text(of: token)) else { return nil }
        index -= 1
        return path(endingAt: &index, afterDot: false)
    }

    /// Reads `a.b` backwards from `index`, leaving it before the name; `a.b.` with `afterDot`.
    private func path(endingAt index: inout Int, afterDot: Bool) -> [String]? {
        var parts: [String] = []
        var expectsDot = afterDot
        while context.tokens.indices.contains(index), parts.count < 4 {
            let token = context.tokens[index]
            if expectsDot {
                guard context.isPunctuation(token, 0x2E) else { break }
            } else {
                guard CompletionEngine.isName(token) else { return nil }
                parts.insert(context.lexer.identifierValue(of: token), at: 0)
            }
            expectsDot.toggle()
            index -= 1
        }
        return parts.isEmpty ? nil : parts
    }
}

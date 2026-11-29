import Foundation
import MySQLKit

/// What can stand at one position, and the schema that was missing to know it.
struct CollectedCandidates: Sendable {
    var parts: [CompletionPart]
    var missingColumns: [TableKey]
    var missingDatabases: [String]
    var autoOpen: CompletionAutoOpen
}

/// Collects the candidates of one position: what its slot allows, resolved against the names in scope.
struct CandidateCollector {
    let context: CompletionContext
    let letterCase: CompletionLetterCase
    var scope: CompletionScope
    /// Candidates made for this position, in the order they are listed while nothing is typed.
    var own: [CompletionCandidate] = []
    var keywords: [CompletionItem] = []
    /// Keywords the grammar does not allow here, offered because everything was asked for.
    var extraKeywords: [CompletionItem] = []
    /// Prepared candidates.
    var parts: [CompletionPart] = []
    var autoOpen = CompletionAutoOpen.whenTyping

    private init(_ context: CompletionContext) {
        self.context = context
        letterCase = CompletionLetterCase(of: context)
        scope = CompletionScope(outline: context.outline, schema: context.schema)
    }

    static func collect(_ context: CompletionContext) -> CollectedCandidates {
        var collector = CandidateCollector(context)
        collector.collect()
        return CollectedCandidates(parts: collector.allParts, missingColumns: collector.scope.missingColumns,
                                   missingDatabases: collector.scope.missingDatabases, autoOpen: collector.autoOpen)
    }

    var schema: SchemaSnapshot { context.schema }

    private mutating func collect() {
        switch context.position.slot {
        case .nothing:
            return
        case .keywords, .statementStart, .index, .intervalUnit:
            break
        case .explainTarget:
            addTables(.target)
        case let .table(role):
            addTables(role)
        case .database:
            addDatabases(qualifying: context.position.isNewName)
            autoOpen = context.position.isNewName ? .whenTyping : .immediately
        case .procedure:
            addProcedures()
        case let .tableAlias(path):
            addAlias(for: path)
        case let .operand(operand):
            addOperand(operand, isJoinCondition: false)
        case let .joinCondition(operand):
            addOperand(operand, isJoinCondition: true)
        case let .column(role, listed):
            addColumns(role, listed: listed)
        case let .member(path, member):
            addMembers(of: path, member)
            return
        case .dataType, .characterSet, .collation, .engine:
            addValues()
        case .window:
            addWindows()
        }
        addKeywords()
    }

    private var allParts: [CompletionPart] {
        let extra = keywordPart(extraKeywords, isExtra: true)
        return [CompletionPart(CompletionSegment(own))] + parts + [keywordPart(keywords, isExtra: false), extra]
    }

    private func keywordPart(_ items: [CompletionItem], isExtra: Bool) -> CompletionPart {
        var part = CompletionPart(CompletionSegment(items.map { CompletionCandidate($0) }))
        part.isExtra = isExtra
        part.finish = { [letterCase] (item: CompletionItem, typed: String) -> CompletionItem in
            item.with(label: letterCase.keyword(item.label, typed: typed), insertText: letterCase.keyword(item.insertText, typed: typed))
        }
        return part
    }

    // MARK: Building blocks

    mutating func add(_ item: CompletionItem, matching part: Range<Int>? = nil) {
        // `` `` `` names nothing.
        guard !item.label.isEmpty else { return }
        own.append(CompletionCandidate(item, matchedPart: part))
    }

    /// `segment` as this position offers it.
    mutating func add(_ segment: CompletionSegment, relevance: Int, boosts: [Int: Int] = [:], minimumPrefix: Int = 0,
                      isExtra: Bool = false, finish: CompletionPart.Finish? = nil) {
        var part = CompletionPart(segment, relevance: relevance)
        part.boosts = boosts
        part.minimumPrefix = minimumPrefix
        part.isExtra = isExtra
        part.finish = finish ?? quoting
        parts.append(part)
    }

    /// Prepared names are quoted where they must be; a back-quoted name takes every one quoted.
    var quoting: CompletionPart.Finish? {
        guard context.isQuoted else { return nil }
        return { (item: CompletionItem, _: String) -> CompletionItem in
            item.kind.isName ? item.with(insertText: SQLText.quoteIdentifier(item.label)) : item
        }
    }

    var hasColumnsOrSnippets: Bool { own.contains { $0.item.kind == .column || $0.item.kind == .snippet } }

    // MARK: Keywords and fixed lists

    private mutating func addKeywords() {
        let place: KeywordItems.Place = switch context.position.slot {
        case .statementStart: .statementStart
        case .operand, .joinCondition, .characterSet, .collation, .engine: .operand
        default: .other
        }
        let isUnit = context.position.slot == .intervalUnit
        for (index, phrase) in context.position.keywords.enumerated() {
            let relevance = CompletionRelevance.keyword + max(0, 99 - index)
            if isUnit || context.position.slot == .dataType {
                let kind: CompletionItem.Kind = isUnit ? .keyword : .dataType
                keywords.append(CompletionItem(kind: kind, label: phrase, insertText: phrase, detail: nil, relevance: relevance))
            } else {
                let isLikely = index == 0 && phrase == "SELECT" && startsQuery
                keywords.append(KeywordItems.item(phrase, relevance: isLikely ? CompletionRelevance.likelyKeyword : relevance, place: place))
            }
        }
        guard context.isWidened else { return }
        let offered = Set(context.position.keywords)
        for word in SQLKeywords.all.subtracting(offered).sorted() {
            extraKeywords.append(KeywordItems.item(word, relevance: CompletionRelevance.widened, place: place))
        }
    }

    /// `a IN (|`, `FROM (|`: a query is likelier than a column or a table.
    private var startsQuery: Bool {
        switch context.position.slot {
        case let .operand(operand), let .joinCondition(operand): operand.comparedWith != nil
        case .table: true
        default: false
        }
    }

    /// What a fixed list allows, as the servers spell it.
    private mutating func addValues() {
        let values: [String]
        switch context.position.slot {
        case .characterSet: values = CompletionKeywords.characterSets
        case .collation: values = CompletionKeywords.collations
        case .engine: values = CompletionKeywords.engines
        default: values = []
        }
        for value in values {
            add(CompletionItem(kind: .value, label: value, insertText: value, detail: nil, relevance: CompletionRelevance.column))
        }
    }

    private mutating func addWindows() {
        for name in context.block?.windows ?? [] {
            add(CompletionItem(kind: .alias, label: name, insertText: context.written(name), detail: "window", relevance: CompletionRelevance.column))
        }
    }
}

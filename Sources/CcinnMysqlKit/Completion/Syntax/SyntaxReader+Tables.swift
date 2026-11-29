import Foundation

/// An index by the words its definition starts with: they decide what it takes.
enum IndexKind {
    case ordinary, fulltext, spatial

    init(_ words: String) {
        self = words.contains("FULLTEXT") ? .fulltext : words.contains("SPATIAL") ? .spatial : .ordinary
    }

    var options: [String] {
        switch self {
        case .ordinary: CompletionKeywords.indexMethodOptions + CompletionKeywords.indexOptions
        case .fulltext: ["WITH PARSER"] + CompletionKeywords.indexOptions
        case .spatial: CompletionKeywords.indexOptions
        }
    }

    var isOrdinary: Bool { self == .ordinary }
}

/// CREATE TABLE: its elements, options and partitions.
extension SyntaxReader {
    mutating func readCreateTable(_ block: Int) {
        offer(.nothing)
        guard isName else { return }
        let table = readNewPath()
        offer(.keywords, ["LIKE"] + CompletionKeywords.tableTail + CompletionKeywords.tableOptions.texts)
        if accept("LIKE") {
            readTable(block, role: .base)
            offer(.nothing)
            return
        }
        let isCopy = word == "(" && word(after: 1) == "LIKE"
        if word == "(", !opensQuery(at: index) { readTableElements(block, table: table) }
        if isCopy { return offer(.nothing) }
        readTableOptions(block, table: table)
    }

    mutating func readTableElements(_ block: Int, table: [String]) {
        readParentheses { (reader: inout SyntaxReader) -> Void in
            var isFirst = true
            repeat {
                reader.readTableElement(block, table: table, isFirst: isFirst)
                isFirst = false
            } while reader.accept(",")
        }
    }

    /// A column, index or constraint of a CREATE TABLE. Ends at the comma or parenthesis after it.
    private mutating func readTableElement(_ block: Int, table: [String], isFirst: Bool) {
        offer(.keywords, isFirst ? CompletionKeywords.firstTableElements : CompletionKeywords.tableElements.texts)
        if isFirst, word == "LIKE" {
            next()
            readTable(block, role: .base)
            offer(.nothing)
        } else if source.kind(at: index) != .quotedIdentifier, let element = acceptTableElement() {
            readConstraint(element, block, table: table)
        } else if let name = acceptName() {
            blocks[block].definedColumns.append(name)
            readColumnDefinition(block, table: table)
        }
        skipElement()
    }

    /// KEY, INDEX, … may be names of columns only when quoted; CHECK and PERIOD need what follows them.
    private mutating func acceptTableElement() -> String? {
        guard CompletionKeywords.tableElements.starts.contains(word) else { return nil }
        if word == "PERIOD", word(after: 1) != "FOR" { return nil }
        return acceptPhrase(CompletionKeywords.tableElements)
    }

    /// Up to the comma or the parenthesis that ends an element.
    mutating func skipElement() {
        while !atEnd, word != ",", word != ")", word != ";" { skipAnything() }
    }

    // MARK: Constraints and indexes

    /// `element` (INDEX, PRIMARY KEY, CONSTRAINT, …) has been read.
    mutating func readConstraint(_ element: String, _ block: Int, table: [String]) {
        switch element {
        case "CONSTRAINT":
            offer(.keywords, CompletionKeywords.constraints.texts)
            if !CompletionKeywords.constraints.starts.contains(word), isName { next() }
            offer(.keywords, CompletionKeywords.constraints.texts)
            if let constraint = acceptPhrase(CompletionKeywords.constraints) { readConstraint(constraint, block, table: table) }
        case "CHECK":
            offer(.nothing)
            readCheck(block)
            offer(.keywords, CompletionKeywords.enforcements)
            _ = acceptPhrase(CompletionKeywords.enforcement)
            offer(.nothing)
        case "FOREIGN KEY":
            readIndexName(methods: [])
            readIndexColumns(table)
            offer(.keywords, ["REFERENCES"])
            if accept("REFERENCES") { readReference() }
        case "PERIOD FOR SYSTEM_TIME":
            offer(.nothing)
            readIndexColumns(table)
        default:
            let kind = IndexKind(element)
            readIndexName(methods: kind.isOrdinary ? CompletionKeywords.indexMethodOptions : [])
            readIndexColumns(table, isSorted: kind.isOrdinary)
            readIndexOptions(kind.options)
        }
    }

    private mutating func readIndexName(methods: [String]) {
        offer(.nothing, methods)
        _ = acceptPhrase(CompletionKeywords.ifNotExists)
        if word != "USING", isName {
            next()
            offer(.nothing, methods)
        }
        readIndexMethod()
        offer(.nothing)
    }

    mutating func readIndexMethod() {
        guard word == "USING" || word == "TYPE" else { return }
        next()
        offer(.keywords, CompletionKeywords.indexMethods.texts)
        _ = acceptPhrase(CompletionKeywords.indexMethods)
    }

    /// `(a, b(10) DESC, (expression))`.
    mutating func readIndexColumns(_ table: [String], isSorted: Bool = false) {
        _ = readNames(followers: isSorted ? CompletionKeywords.sortDirections : []) { (names: [String]) -> CompletionPosition.Slot in
            .column(.ddl(table: table), listed: names)
        }
    }

    /// What an index takes after its columns. CREATE and DROP INDEX end with `statementOptions`, after all of `options`.
    mutating func readIndexOptions(_ options: [String], statementOptions: [String] = []) {
        var rest = options + statementOptions
        while !atEnd, word != ",", word != ")", word != ";" {
            let position = index
            let offered = rest
            let option = acceptPhrase(CompletionKeywords.allIndexOptions, offering: { offered.contains($0) }) ?? ""
            if statementOptions.contains(option) { rest.removeAll { !statementOptions.contains($0) } }
            rest.removeAll { $0 == option || Self.excludes(option, $0) }
            if index == position { skipAnything() }
            if CompletionKeywords.indexOptionsWithValue.contains(option) { readOptionValue(option) }
        }
        offer(.keywords, rest)
    }

    private static func excludes(_ option: String, _ other: String) -> Bool {
        switch option {
        case "USING BTREE", "USING HASH": other.hasPrefix("USING")
        case "VISIBLE": other == "INVISIBLE"
        case "INVISIBLE": other == "VISIBLE"
        default: false
        }
    }

    /// `[=] value`.
    private mutating func readOptionValue(_ option: String) {
        offerOptionValue(option)
        accept("=")
        offerOptionValue(option)
        if word != ",", word != ")", word != ";" { skipAnything() }
    }

    // MARK: Options

    /// Options after a table's definitions, and the query that may end a CREATE TABLE.
    mutating func readTableOptions(_ block: Int, table: [String]) {
        var written: Set<String> = []
        var isListed = false
        while true {
            if atEnd {
                let rest = CompletionKeywords.tableOptions.texts.filter { Self.isMissing($0, in: written) }
                // After a comma only an option follows.
                let likely: [String] = Array(rest.prefix(6))
                let others: [String] = Array(rest.dropFirst(6))
                offer(.keywords, isListed ? rest : likely + CompletionKeywords.tableTail + others)
            }
            guard !atEnd, word != ";" else { return }
            if word == "PARTITION" {
                readPartitioning(block, table: table, followers: CompletionKeywords.tableQuery)
                readTableQuery(block)
                return
            }
            if readTableQuery(block) { return }
            written.insert(readTableOption(written))
            isListed = accept(",")
        }
    }

    /// `[IGNORE | REPLACE] [AS] query` at the end of a CREATE TABLE; whether there was one.
    @discardableResult
    private mutating func readTableQuery(_ block: Int) -> Bool {
        if word == "IGNORE" || word == "REPLACE" {
            next()
            offer(.keywords, CompletionKeywords.queryStarters + ["AS"])
        }
        if accept("AS") { offer(.keywords, CompletionKeywords.queryStarters) }
        guard word == "WITH" && !isSystemVersioning || startsQueryTerm else { return false }
        readDefiningQuery(block)
        return true
    }

    /// MariaDB's `WITH SYSTEM VERSIONING`, no common table.
    private var isSystemVersioning: Bool { word(after: 1) == "SYSTEM" && (source.isLast(index + 1) || word(after: 2) == "VERSIONING") }

    /// `ENGINE [=] InnoDB`, `DEFAULT CHARSET = utf8mb4`; the group of options it is of. Those `written` are not offered.
    mutating func readTableOption(_ written: Set<String> = []) -> String {
        let position = index
        let option = acceptPhrase(CompletionKeywords.tableOptions, offering: { Self.isMissing($0, in: written) }) ?? ""
        if index == position { skipAnything() }
        offerOptionValue(option)
        if accept("=") {
            offerOptionValue(option)
            skipOptionValue()
        } else if !option.isEmpty, option != "WITH SYSTEM VERSIONING" {
            skipOptionValue()
        }
        return Self.group(ofOption: option)
    }

    private static func isMissing(_ option: String, in written: Set<String>) -> Bool { !written.contains(group(ofOption: option)) }

    /// Options of one group set the same.
    static func group(ofOption option: String) -> String {
        if option.hasSuffix("CHARACTER SET") || option.hasSuffix("CHARSET") { return "CHARSET" }
        return option.hasSuffix("COLLATE") ? "COLLATE" : option
    }

    private mutating func skipOptionValue() {
        if word != ",", word != ")", word != ";", !CompletionKeywords.queryStarters.contains(word) { skipAnything() }
    }

    /// What the option read last may be set to.
    mutating func offerOptionValue(_ option: String) {
        switch option {
        case "ENGINE": offer(.engine)
        case "CHARACTER SET", "CHARSET", "DEFAULT CHARACTER SET", "DEFAULT CHARSET": offer(.characterSet)
        case "COLLATE", "DEFAULT COLLATE": offer(.collation)
        case "ROW_FORMAT": offer(.keywords, CompletionKeywords.rowFormats)
        case "ALGORITHM": offer(.keywords, CompletionKeywords.alterAlgorithms)
        case "LOCK": offer(.keywords, CompletionKeywords.alterLocks)
        default: offer(.nothing)
        }
    }

    /// The query of CREATE TABLE … AS or of a view, which sees nothing of the definition.
    mutating func readDefiningQuery(_ block: Int, tail: [String] = []) {
        let outerTail = queryTail
        queryTail = (depth, tail)
        let query = openBlock(.select, nesting: .derivedTable, parent: block)
        readQuery(query)
        closeBlock(query)
        queryTail = outerTail
    }

    // MARK: Partitions

    /// `PARTITION BY RANGE (a) PARTITIONS 4 SUBPARTITION BY HASH (b) SUBPARTITIONS 2 (PARTITION p …)`.
    mutating func readPartitioning(_ block: Int, table: [String], followers: [String] = []) {
        next()
        offer(.keywords, ["BY"])
        guard accept("BY") else { return }
        offer(.keywords, CompletionKeywords.partitionings.texts)
        readPartitionFunction(CompletionKeywords.partitionings, block, table: table)
        offer(.keywords, ["PARTITIONS", "SUBPARTITION BY"] + followers)
        if accept("PARTITIONS") {
            offer(.nothing)
            next()
            offer(.keywords, ["SUBPARTITION BY"] + followers)
        }
        if accept("SUBPARTITION") {
            offer(.keywords, ["BY"])
            accept("BY")
            offer(.keywords, CompletionKeywords.subpartitionings.texts)
            readPartitionFunction(CompletionKeywords.subpartitionings, block, table: table)
            offer(.keywords, ["SUBPARTITIONS"] + followers)
            if accept("SUBPARTITIONS") {
                offer(.nothing)
                next()
            }
        }
        if word == "(", !opensQuery(at: index) { readPartitions() }
        offer(.keywords, followers)
    }

    /// `RANGE (expression)`, `LIST COLUMNS (a, b)`.
    private mutating func readPartitionFunction(_ functions: KeywordPhrases, _ block: Int, table: [String]) {
        guard let function = acceptPhrase(functions) else { return }
        offer(.nothing)
        if function.hasSuffix("COLUMNS") || function.hasSuffix("KEY") { return readIndexColumns(table) }
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.offer(.column(.ddl(table: table), listed: []))
            var context = ExpressionContext(clause: .other, block: block)
            context.isSum = true
            reader.readExpression(context)
        }
    }

    /// The definitions of partitions, between parentheses.
    mutating func readPartitions() {
        readParentheses { (reader: inout SyntaxReader) -> Void in
            repeat { reader.readPartition("PARTITION") } while reader.accept(",")
        }
    }

    /// `PARTITION p VALUES LESS THAN (10) ENGINE = InnoDB (SUBPARTITION s, …)`, or a SUBPARTITION inside one.
    private mutating func readPartition(_ kind: String) {
        offer(.keywords, [kind])
        guard accept(kind) else { return skipElement() }
        offer(.nothing)
        if isName { next() }
        var options: [String] = CompletionKeywords.partitionOptions.texts
        if kind == "PARTITION" {
            offer(.keywords, CompletionKeywords.partitionValues.texts + options)
            if let values = acceptPhrase(CompletionKeywords.partitionValues), !values.hasSuffix("MAXVALUE") {
                offer(.nothing)
                skipParentheses()
            }
        }
        while !atEnd, word != ",", word != ")", word != ";" {
            if word == "(", kind == "PARTITION" {
                readParentheses { (reader: inout SyntaxReader) -> Void in
                    repeat { reader.readPartition("SUBPARTITION") } while reader.accept(",")
                }
                break
            }
            let position = index
            let offered = options
            let option = acceptPhrase(CompletionKeywords.partitionOptions, offering: { offered.contains($0) })
            if index == position { skipAnything() }
            options.removeAll { $0 == option }
            if let option { readOptionValue(option) }
        }
        offer(.keywords, options)
    }
}

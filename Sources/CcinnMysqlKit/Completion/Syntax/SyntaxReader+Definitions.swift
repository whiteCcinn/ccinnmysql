import Foundation

/// CREATE, ALTER, DROP and the definitions inside them.
extension SyntaxReader {
    // MARK: CREATE

    mutating func readCreate(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        offer(.keywords, CompletionKeywords.createObjects.texts)
        readDefinitionPrefix(CompletionKeywords.createObjects)
        guard let object = acceptPhrase(CompletionKeywords.createObjects) else { return }
        let kind = object.split(separator: " ").first { !CompletionKeywords.objectModifiers.contains(String($0)) } ?? ""
        switch kind {
        case "TABLE": readCreateTable(block)
        case "VIEW": readViewDefinition(block)
        case "INDEX": readCreateIndex(block)
        case "DATABASE", "SCHEMA":
            readNewName()
            readDatabaseOptions()
        case "TRIGGER": readCreateTrigger(block)
        case "PROCEDURE", "FUNCTION": readCreateRoutine(block)
        case "EVENT": readEvent(block)
        case "USER", "ROLE": readAccount()
        default:
            readNewName()
        }
    }

    /// OR REPLACE, ALGORITHM, DEFINER, SQL SECURITY, TEMPORARY, …, before the kind of object.
    private mutating func readDefinitionPrefix(_ objects: KeywordPhrases) {
        while !atEnd {
            switch word {
            case "OR":
                next()
                offer(.keywords, ["REPLACE"])
                accept("REPLACE")
            case "ALGORITHM":
                next()
                offer(.nothing)
                accept("=")
                offer(.keywords, CompletionKeywords.viewAlgorithms)
                next()
            case "DEFINER":
                next()
                offer(.nothing)
                accept("=")
                offer(.keywords, ["CURRENT_USER"])
                readAccountName()
            case "SQL":
                next()
                offer(.keywords, ["SECURITY DEFINER", "SECURITY INVOKER"])
                accept("SECURITY")
                offer(.keywords, ["DEFINER", "INVOKER"])
                next()
            default:
                return
            }
            offer(.keywords, CompletionKeywords.afterDefinitionPrefix)
        }
    }

    /// `user@host`, `'user'@'host'`, CURRENT_USER.
    private mutating func readAccountName() {
        guard word == "CURRENT_USER" || isName || source.isString(at: index) else { return }
        next()
        skipParentheses()
        // `@'host'` is the variable `@` and a string.
        if source.kind(at: index) == .variable {
            next()
            if source.touch(index - 1, index), source.isString(at: index) || source.kind(at: index) == .quotedIdentifier { next() }
        }
    }

    /// A name that does not exist yet: nothing to suggest.
    private mutating func readNewName() {
        offer(.nothing)
        if isName || source.isString(at: index) { _ = readNewPath() }
    }

    private mutating func readNewPath() -> [String] {
        var path = [source.name(at: index)]
        next()
        while accept(".") {
            offer(.nothing)
            guard source.isMember(at: index) else { break }
            path.append(source.name(at: index))
            next()
        }
        return path
    }

    // MARK: CREATE TABLE

    private mutating func readCreateTable(_ block: Int) {
        offer(.nothing)
        guard isName else { return }
        let table = readNewPath()
        offer(.keywords, ["LIKE", "AS", "SELECT"] + CompletionKeywords.tableOptions.texts)
        if accept("LIKE") {
            readTable(block, role: .target)
            return
        }
        if word == "(", !opensQuery(at: index) {
            readParentheses { (reader: inout SyntaxReader) -> Void in
                repeat { reader.readTableElement(block, table: table) } while reader.accept(",")
            }
        }
        readTableOptions(block, table: table)
    }

    /// A column, index or constraint of a CREATE TABLE. Ends at the comma or parenthesis after it.
    private mutating func readTableElement(_ block: Int, table: [String]) {
        offer(.keywords, CompletionKeywords.tableElements.texts)
        if word == "LIKE" {
            next()
            readTable(block, role: .target)
        } else if source.kind(at: index) != .quotedIdentifier, let element = acceptTableElement() {
            readConstraint(element, block, table: table)
        } else if let name = acceptName() {
            blocks[block].definedColumns.append(name)
            readColumnDefinition(block, table: table, places: [])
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
    private mutating func skipElement() {
        while !atEnd, word != ",", word != ")", word != ";" { skipAnything() }
    }

    /// `element` (INDEX, PRIMARY KEY, CONSTRAINT, …) has been read.
    private mutating func readConstraint(_ element: String, _ block: Int, table: [String]) {
        switch element {
        case "CONSTRAINT":
            offer(.keywords, CompletionKeywords.constraints.texts)
            if !CompletionKeywords.constraints.starts.contains(word), isName { next() }
            offer(.keywords, CompletionKeywords.constraints.texts)
            if let constraint = acceptPhrase(CompletionKeywords.constraints) { readConstraint(constraint, block, table: table) }
        case "CHECK":
            offer(.nothing)
            readCheck(block)
            offer(.keywords, ["ENFORCED", "NOT ENFORCED"])
        case "FOREIGN KEY":
            readIndexName()
            readIndexColumns(table)
            offer(.keywords, ["REFERENCES"])
            if accept("REFERENCES") { readReference(block) }
        case "PERIOD FOR SYSTEM_TIME":
            readIndexColumns(table)
        default:
            readIndexName()
            readIndexColumns(table)
            readIndexOptions()
        }
    }

    private mutating func readIndexName() {
        offer(.keywords, ["USING BTREE", "USING HASH"])
        _ = acceptPhrase(CompletionKeywords.ifNotExists)
        if word != "USING", isName { next() }
        readIndexMethod()
    }

    private mutating func readIndexMethod() {
        guard word == "USING" || word == "TYPE" else { return }
        next()
        offer(.keywords, CompletionKeywords.indexMethods.texts)
        _ = acceptPhrase(CompletionKeywords.indexMethods)
        offer(.keywords, ["ON"])
    }

    /// `(a, b(10) DESC, (expression))`.
    private mutating func readIndexColumns(_ table: [String]) {
        _ = readNames(followers: CompletionKeywords.sortDirections) { (names: [String]) -> CompletionPosition.Slot in
            .column(.ddl(table: table), listed: names)
        }
    }

    private mutating func readIndexOptions() {
        offer(.keywords, CompletionKeywords.indexOptions)
        while !atEnd, word != ",", word != ")", word != ";" {
            let option = word
            if option == "USING" {
                readIndexMethod()
            } else {
                skipAnything()
                offerOptionValue(option)
                accept("=")
                offerOptionValue(option)
                if word != ",", word != ")", word != ";" { skipAnything() }
            }
            offer(.keywords, CompletionKeywords.indexOptions)
        }
    }

    /// `(condition)` of a CHECK, `(expression)` of a generated column.
    private mutating func readCheck(_ block: Int) {
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.readQueryOrList(ExpressionContext(clause: .other, block: block))
        }
    }

    /// `REFERENCES t (a) ON DELETE CASCADE`, from the table on.
    private mutating func readReference(_ block: Int) {
        offer(.table(.target))
        guard isName else { return }
        let path = readPath(of: .table(.target)).parts
        readIndexColumns(path)
        offer(.keywords, CompletionKeywords.referenceOptions.texts)
        while let option = acceptPhrase(CompletionKeywords.referenceOptions) {
            if option.hasPrefix("ON") {
                offer(.keywords, CompletionKeywords.referenceActions.texts)
                _ = acceptPhrase(CompletionKeywords.referenceActions)
            }
            offer(.keywords, CompletionKeywords.referenceOptions.texts)
        }
    }

    /// The type and the attributes of a column whose name has been read. `places` may end it: FIRST, AFTER.
    mutating func readColumnDefinition(_ block: Int, table: [String], places: [String]) {
        readDataType(CompletionKeywords.dataTypes)
        let attributes = CompletionKeywords.columnAttributes.texts + places
        offer(.keywords, attributes)
        while !atEnd, word != ",", word != ")", word != ";" {
            let position = index
            if word == "AFTER" || word == "FIRST", !places.isEmpty {
                if accept("AFTER") {
                    offer(.column(.ddl(table: table), listed: []))
                    if isName { _ = readPath(of: .column) }
                } else {
                    next()
                }
            } else if let attribute = acceptPhrase(CompletionKeywords.columnAttributes) {
                readValue(of: attribute, block)
            }
            if index == position { skipAnything() }
            offer(.keywords, attributes)
        }
    }

    private mutating func readValue(of attribute: String, _ block: Int) {
        switch attribute {
        case "DEFAULT":
            offer(.keywords, CompletionKeywords.columnDefaults)
            if word == "(" { readCheck(block) } else { next() }
            skipParentheses()
        case "DEFAULT CURRENT_TIMESTAMP", "ON UPDATE CURRENT_TIMESTAMP":
            skipParentheses()
        case "ON UPDATE", "ON DELETE":
            offer(.keywords, ["CURRENT_TIMESTAMP"] + CompletionKeywords.referenceActions.texts)
            if acceptPhrase(CompletionKeywords.referenceActions) == nil { next() }
        case "MATCH":
            offer(.keywords, ["FULL", "PARTIAL", "SIMPLE"])
            next()
        case "COMMENT", "SRID":
            offer(.nothing)
            next()
        case "COLLATE":
            readCollation()
        case "CHARACTER SET", "CHARSET":
            readCharacterSet()
        case "GENERATED ALWAYS AS", "AS":
            offer(.nothing)
            readCheck(block)
        case "CHECK":
            offer(.nothing)
            readCheck(block)
        case "REFERENCES":
            readReference(block)
        case "COLUMN_FORMAT":
            offer(.keywords, ["FIXED", "DYNAMIC", "DEFAULT"])
            next()
        case "STORAGE":
            offer(.keywords, ["DISK", "MEMORY"])
            next()
        case "CONSTRAINT":
            offer(.keywords, ["CHECK"])
            if word != "CHECK", isName { next() }
        default:
            break
        }
    }

    // MARK: Table options

    /// Options after a table's definitions, and the query that may end a CREATE TABLE.
    mutating func readTableOptions(_ block: Int, table: [String]) {
        offer(.keywords, CompletionKeywords.tableOptions.texts)
        while !atEnd, word != ";" {
            if word == "AS" || word == "SELECT" || word == "WITH" || word == "TABLE" || word == "VALUES" || word == "(" {
                if accept("AS") { offer(.keywords, CompletionKeywords.queryStarters) }
                if word == "WITH" || startsQueryTerm {
                    readDefiningQuery(block)
                    return
                }
            }
            if word == "PARTITION" || word == "SUBPARTITION" {
                readPartitioning(block, table: table)
                return
            }
            readTableOption()
            accept(",")
            offer(.keywords, CompletionKeywords.tableOptions.texts)
        }
    }

    /// `ENGINE [=] InnoDB`, `DEFAULT CHARSET = utf8mb4`.
    mutating func readTableOption() {
        let position = index
        let option = acceptPhrase(CompletionKeywords.tableOptions) ?? ""
        if index == position { skipAnything() }
        offerOptionValue(option)
        if accept("=") {
            offerOptionValue(option)
            skipOptionValue()
        } else if Self.takesValue(option) {
            skipOptionValue()
        }
    }

    private static func takesValue(_ option: String) -> Bool {
        !option.isEmpty && option != "IGNORE" && option != "REPLACE" && option != "WITH SYSTEM VERSIONING"
    }

    private mutating func skipOptionValue() {
        if word != ",", word != ")", word != ";", !CompletionKeywords.queryStarters.contains(word) { skipAnything() }
    }

    /// What the option read last may be set to.
    private mutating func offerOptionValue(_ option: String) {
        switch option {
        case "ENGINE": offer(.engine)
        case "CHARACTER SET", "CHARSET", "DEFAULT CHARACTER SET", "DEFAULT CHARSET": offer(.characterSet, ["DEFAULT"])
        case "COLLATE", "DEFAULT COLLATE": offer(.collation)
        case "ROW_FORMAT": offer(.keywords, CompletionKeywords.rowFormats)
        case "ALGORITHM": offer(.keywords, CompletionKeywords.alterAlgorithms)
        case "LOCK": offer(.keywords, CompletionKeywords.alterLocks)
        case "AS", "SELECT", "IGNORE", "REPLACE": offer(.keywords, CompletionKeywords.queryStarters)
        default: offer(.nothing)
        }
    }

    /// The query of CREATE TABLE … AS or of a view, which sees nothing of the definition.
    private mutating func readDefiningQuery(_ block: Int, tail: [String] = []) {
        let outerTail = queryTail
        queryTail = (depth, tail)
        let query = openBlock(.select, nesting: .derivedTable, parent: block)
        readQuery(query)
        closeBlock(query)
        queryTail = outerTail
    }

    private mutating func readPartitioning(_ block: Int, table: [String]) {
        while !atEnd, word != ";" {
            switch word {
            case "PARTITION", "SUBPARTITION":
                next()
                offer(.keywords, ["BY"])
                accept("BY")
                offer(.keywords, CompletionKeywords.partitionings.texts)
            case "(":
                readPartitionParentheses(block, table: table)
                offer(.keywords, CompletionKeywords.partitionings.texts)
            default:
                if acceptPhrase(CompletionKeywords.partitionings) != nil {
                    offer(.nothing)
                } else if word == "AS" || word == "SELECT" {
                    accept("AS")
                    if startsQueryTerm { readDefiningQuery(block) }
                    return
                } else {
                    skipAnything()
                    offer(.keywords, CompletionKeywords.partitionings.texts)
                }
            }
        }
    }

    /// `(created_at)`, or the partitions' definitions.
    private mutating func readPartitionParentheses(_ block: Int, table: [String]) {
        if word(after: 1) == "PARTITION" {
            readParentheses { (reader: inout SyntaxReader) -> Void in
                while !reader.atEnd, reader.word != ")" {
                    reader.offer(.keywords, CompletionKeywords.partitionDefinitions)
                    if reader.accept("PARTITION") {
                        reader.offer(.nothing)
                        reader.next()
                    } else if reader.acceptPhrase(CompletionKeywords.partitionValues) == nil {
                        reader.skipAnything()
                    }
                    reader.offer(.keywords, CompletionKeywords.partitionValues.texts)
                }
            }
            return
        }
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.offer(.column(.ddl(table: table), listed: []), CompletionKeywords.partitionDefinitions)
            reader.readQueryOrList(ExpressionContext(clause: .other, block: block))
        }
    }

    // MARK: Indexes

    private mutating func readCreateIndex(_ block: Int) {
        offer(.nothing)
        if word != "ON", word != "USING", isName { next() }
        offer(.keywords, CompletionKeywords.afterIndexName)
        readIndexMethod()
        guard accept("ON"), let table = readTable(block, role: .target) else { return }
        offer(.nothing)
        readIndexColumns(table)
        readIndexOptions()
    }

    // MARK: Views, triggers, routines, events, databases, accounts

    private mutating func readViewDefinition(_ block: Int) {
        readNewName()
        offer(.keywords, ["AS"])
        if word == "(" { _ = readNames { _ in .nothing } }
        offer(.keywords, ["AS"])
        guard accept("AS") else { return }
        offer(.keywords, CompletionKeywords.queryStarters)
        guard word == "WITH" || startsQueryTerm else { return }
        readDefiningQuery(block, tail: CompletionKeywords.checkOptions.texts)
        _ = acceptPhrase(CompletionKeywords.checkOptions)
    }

    private mutating func readCreateTrigger(_ block: Int) {
        readNewName()
        offer(.keywords, CompletionKeywords.triggerTimes.texts)
        guard let time = acceptPhrase(CompletionKeywords.triggerTimes) else { return }
        offer(.table(.target))
        guard isName else { return }
        let start = index
        let path = readPath(of: .table(.target))
        for (row, event) in [("NEW", "DELETE"), ("OLD", "INSERT")] where path.isComplete && !time.contains(event) {
            blocks[block].sources.append(SQLOutline.Source(kind: .table(path: path.parts), alias: row, columnAliases: nil,
                                                           range: range(from: start), isJoined: false))
        }
        offer(.keywords, CompletionKeywords.triggerRows.texts)
        guard acceptPhrase(CompletionKeywords.triggerRows) != nil else { return }
        if acceptPhrase(CompletionKeywords.triggerOrders) != nil {
            offer(.nothing)
            if isName { next() }
        }
        // The body sees the rows NEW and OLD.
        expectBody(nesting: .subquery, parent: block)
    }

    private mutating func readCreateRoutine(_ block: Int) {
        readNewName()
        offer(.nothing)
        readParentheses { (reader: inout SyntaxReader) -> Void in reader.readParameters() }
        while !atEnd, word != ";" {
            offer(.keywords, CompletionKeywords.routineOptions.texts)
            if word == "BEGIN" || word == "RETURN" { break }
            let position = index
            let option = acceptPhrase(CompletionKeywords.routineOptions)
            switch option {
            case "RETURNS":
                readDataType(CompletionKeywords.dataTypes)
                if acceptPhrase(KeywordPhrases("CHARACTER SET, CHARSET")) != nil { readCharacterSet() }
            case "COMMENT":
                offer(.nothing)
                next()
            case nil where index == position:
                if source.kind(at: index) == .keyword { return }
                skipAnything()
            default:
                break
            }
        }
        offer(.keywords, CompletionKeywords.routineOptions.texts)
    }

    private mutating func readParameters() {
        repeat {
            offer(.keywords, CompletionKeywords.parameterModeList)
            if CompletionKeywords.parameterModes.contains(word) { next() }
            offer(.nothing)
            guard isName else { return }
            next()
            readDataType(CompletionKeywords.dataTypes)
            skipElement()
            offer(.nothing)
        } while accept(",")
    }

    /// The statement a trigger, routine or event runs comes next, as a block of its own.
    private mutating func expectBody(nesting: SQLOutline.Nesting, parent: Int?) {
        offer(.statementStart, ["BEGIN"] + CompletionKeywords.statementStarters)
        statementNesting = (nesting, parent)
    }

    private mutating func readEvent(_ block: Int) {
        readNewName()
        while !atEnd, word != ";" {
            offer(.keywords, CompletionKeywords.eventOptions.texts)
            let position = index
            switch acceptPhrase(CompletionKeywords.eventOptions) {
            case "DO":
                expectBody(nesting: .statement, parent: nil)
                return
            case "ON SCHEDULE EVERY":
                readEventInterval(block)
            case "ON SCHEDULE AT", "STARTS", "ENDS":
                var context = ExpressionContext(clause: .other, block: block)
                context.startsItem = false
                context.followers = ["STARTS", "ENDS", "ON COMPLETION PRESERVE", "DO"]
                readExpression(context)
            default:
                if index == position { skipAnything() }
            }
        }
        offer(.keywords, CompletionKeywords.eventOptions.texts)
    }

    /// `EVERY 1 DAY`, `EVERY '1:30' HOUR_MINUTE`.
    private mutating func readEventInterval(_ block: Int) {
        offer(.operand(CompletionPosition.Operand(clause: .other, startsItem: false)), CompletionKeywords.valueStarters)
        if word == "(" { readCheck(block) } else { next() }
        offer(.intervalUnit, CompletionKeywords.intervalUnits)
        if CompletionKeywords.intervalUnitWords.contains(word) { next() }
    }

    private mutating func readDatabaseOptions() {
        offer(.keywords, CompletionKeywords.databaseOptions.texts)
        while !atEnd, word != ";" {
            let position = index
            let option = acceptPhrase(CompletionKeywords.databaseOptions) ?? ""
            if index == position { skipAnything() }
            offerOptionValue(option)
            accept("=")
            offerOptionValue(option)
            skipOptionValue()
            offer(.keywords, CompletionKeywords.databaseOptions.texts)
        }
    }

    private mutating func readAccount() {
        repeat {
            offer(.nothing)
            readAccountName()
            offer(.keywords, CompletionKeywords.accountOptions.texts)
            while !atEnd, word != ",", word != ";" {
                if acceptPhrase(CompletionKeywords.accountOptions) != nil {
                    offer(.nothing)
                } else if !atEnd {
                    skipAnything()
                    offer(.keywords, CompletionKeywords.accountOptions.texts)
                }
            }
        } while accept(",")
    }

    // MARK: ALTER

    mutating func readAlter(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        offer(.keywords, CompletionKeywords.alterObjects.texts)
        readDefinitionPrefix(CompletionKeywords.alterObjects)
        guard let object = acceptPhrase(CompletionKeywords.alterObjects) else { return }
        switch object {
        case "TABLE", "IGNORE TABLE", "ONLINE TABLE", "TABLE IF EXISTS":
            guard let table = readTable(block, role: .target) else { return }
            readAlterTable(block, table: table)
        case "VIEW":
            offer(.table(.view))
            readViewDefinition(block)
        case "DATABASE", "SCHEMA":
            offer(.database)
            if isName { next() }
            readDatabaseOptions()
        case "PROCEDURE", "FUNCTION":
            offer(object == "PROCEDURE" ? .procedure : .nothing)
            if isName { _ = readPath(of: .procedure) }
            offer(.keywords, CompletionKeywords.routineOptions.texts)
        case "EVENT":
            readEvent(block)
        case "USER":
            readAccount()
        default:
            readNewName()
        }
    }

    private mutating func readAlterTable(_ block: Int, table: [String]) {
        repeat {
            offer(.keywords, CompletionKeywords.alterTableActions.texts + CompletionKeywords.tableOptions.texts)
            let position = index
            if let action = acceptPhrase(CompletionKeywords.alterTableActions) {
                readAlterAction(action, block, table: table)
            } else if CompletionKeywords.tableOptions.starts.contains(word), word != "SELECT", word != "AS" {
                if word == "PARTITION" {
                    readPartitioning(block, table: table)
                } else {
                    readTableOption()
                }
            }
            if index == position { next() }
            skipElement()
        } while accept(",")
    }

    private mutating func readAlterAction(_ action: String, _ block: Int, table: [String]) {
        let words = action.split(separator: " ").map(String.init)
        let verb = words.first ?? ""
        let object = words.count > 1 ? words[1] : ""
        switch verb {
        case "ADD": readAdd(words.dropFirst().joined(separator: " "), block, table: table)
        case "DROP": readDropAction(object, table: table)
        case "MODIFY":
            offer(.column(.ddl(table: table), listed: []))
            readAlteredColumn(block, table: table)
        case "CHANGE":
            offer(.column(.ddl(table: table), listed: []))
            guard isName else { return }
            _ = readPath(of: .column)
            offer(.nothing)
            readAlteredColumn(block, table: table)
        case "RENAME": readRenameAction(object, table: table)
        case "ALTER": readAlterPart(object, table: table)
        case "CONVERT":
            readCharacterSet()
            offer(.keywords, ["COLLATE"])
            if accept("COLLATE") { readCollation() }
        case "ORDER":
            var context = ExpressionContext(clause: .orderBy, block: block)
            context.startsItem = true
            readSortKeys(context)
        case "ALGORITHM", "LOCK":
            offerOptionValue(action)
            accept("=")
            offerOptionValue(action)
            skipOptionValue()
        default:
            offer(.nothing)
        }
        offer(.keywords)
    }

    private mutating func readAlteredColumn(_ block: Int, table: [String]) {
        guard isName else { return }
        _ = readPath(of: .column)
        readColumnDefinition(block, table: table, places: CompletionKeywords.columnPlaces)
    }

    /// ADD [COLUMN] name …, ADD [COLUMN] (a …, b …), ADD INDEX …, ADD CONSTRAINT ….
    private mutating func readAdd(_ object: String, _ block: Int, table: [String]) {
        switch object {
        case "", "COLUMN", "COLUMN IF NOT EXISTS":
            offer(object.isEmpty ? .keywords : .nothing)
            if word == "(" {
                readParentheses { (reader: inout SyntaxReader) -> Void in
                    repeat { reader.readTableElement(block, table: table) } while reader.accept(",")
                }
            } else if isName {
                next()
                readColumnDefinition(block, table: table, places: CompletionKeywords.columnPlaces)
            }
        case "PARTITION":
            offer(.nothing)
            if word == "(" { readPartitionParentheses(block, table: table) }
        default:
            readConstraint(object.replacingOccurrences(of: " IF NOT EXISTS", with: ""), block, table: table)
        }
    }

    private mutating func readDropAction(_ object: String, table: [String]) {
        switch object {
        case "", "COLUMN":
            offer(.column(.ddl(table: table), listed: []))
            if isName { _ = readPath(of: .column) }
        case "INDEX", "KEY":
            offer(.index(table: table))
            if isName { next() }
        default:
            offer(.nothing)
        }
    }

    private mutating func readRenameAction(_ object: String, table: [String]) {
        switch object {
        case "COLUMN":
            offer(.column(.ddl(table: table), listed: []))
        case "INDEX", "KEY":
            offer(.index(table: table))
        case "":
            offer(.keywords)
            return
        default:
            offer(.database, isNewName: true)
            return
        }
        guard isName else { return }
        next()
        offer(.keywords, ["TO"])
        if accept("TO") {
            offer(.nothing)
            if isName { next() }
        }
    }

    private mutating func readAlterPart(_ object: String, table: [String]) {
        switch object {
        case "", "COLUMN":
            offer(.column(.ddl(table: table), listed: []))
            guard isName else { return }
            next()
            offer(.keywords, CompletionKeywords.alterColumnActions.texts)
            if acceptPhrase(CompletionKeywords.alterColumnActions) == "SET DEFAULT" { offer(.keywords, CompletionKeywords.columnDefaults) }
        case "INDEX":
            offer(.index(table: table))
            guard isName else { return }
            next()
            offer(.keywords, CompletionKeywords.alterIndexActions)
        default:
            offer(.nothing)
        }
    }

    // MARK: DROP, TRUNCATE, RENAME

    mutating func readDrop(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        offer(.keywords, CompletionKeywords.dropObjects.texts)
        guard let object = acceptPhrase(CompletionKeywords.dropObjects) else { return }
        let kind = object.split(separator: " ").first { !CompletionKeywords.objectModifiers.contains(String($0)) } ?? ""
        let condition: [String] = object.hasSuffix("IF EXISTS") ? [] : ["IF EXISTS"]
        switch kind {
        case "TABLE", "TABLES":
            readTableList(block, role: .target, openers: condition, followers: CompletionKeywords.dropBehaviours)
        case "VIEW":
            readTableList(block, role: .view, openers: condition, followers: CompletionKeywords.dropBehaviours)
        case "DATABASE", "SCHEMA":
            offer(.database, condition)
        case "PROCEDURE":
            offer(.procedure, condition)
            if isName { _ = readPath(of: .procedure) }
        case "INDEX":
            readDropIndex(block, openers: condition)
        default:
            offer(.nothing)
        }
    }

    /// `DROP INDEX i ON t`: the table may stand after the cursor already (`CompletionPosition.locate` looks).
    private mutating func readDropIndex(_ block: Int, openers: [String]) {
        offer(.index(table: []), openers)
        if word != "ON", isName { next() }
        offer(.keywords, ["ON"])
        if accept("ON") {
            readTable(block, role: .target)
            offer(.keywords, ["ALGORITHM", "LOCK"])
            readIndexOptions()
        }
    }

    mutating func readTruncate(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        readTable(block, role: .target, keywords: ["TABLE"])
        if accept("TABLE") { readTable(block, role: .target) }
        offer(.nothing)
    }

    mutating func readRename(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        offer(.keywords, CompletionKeywords.renameObjects.texts)
        guard let object = acceptPhrase(CompletionKeywords.renameObjects), object != "USER" else { return }
        repeat {
            readTable(block, role: .target, keywords: CompletionKeywords.ifExists.texts)
            offer(.keywords, ["TO"])
            guard accept("TO") else { return }
            // Only the database before the new name can be suggested.
            offer(.database, isNewName: true)
            if isName { _ = readNewPath() }
            offer(.nothing)
        } while accept(",")
    }

    /// `a, b, c` of existing tables or views.
    mutating func readTableList(_ block: Int, role: CompletionPosition.TableRole, openers: [String] = [], followers: [String] = []) {
        repeat {
            readTable(block, role: role, keywords: openers)
            offer(.keywords, followers)
        } while accept(",")
    }
}

import Foundation

/// CREATE, ALTER, DROP and the definitions inside them.
extension SyntaxReader {
    // MARK: CREATE

    mutating func readCreate(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        offer(.keywords, CompletionKeywords.createObjects.texts)
        let objects = readDefinitionPrefix(CompletionKeywords.createObjects, defined: CompletionKeywords.definedObjects)
        guard let object = acceptPhrase(objects) else { return }
        let kind = object.split(separator: " ").first { !CompletionKeywords.objectModifiers.contains(String($0)) } ?? ""
        switch kind {
        case "TABLE": readCreateTable(block)
        case "VIEW": readViewDefinition(block)
        case "INDEX": readCreateIndex(block, IndexKind(object))
        case "DATABASE", "SCHEMA":
            readNewName()
            readDatabaseOptions(CompletionKeywords.databaseOptions.texts)
        case "TRIGGER": readCreateTrigger(block)
        case "PROCEDURE", "FUNCTION": readCreateRoutine(block, isFunction: kind == "FUNCTION")
        case "EVENT": readEvent(block, isNew: true)
        case "USER": readAccounts(isNew: true)
        case "ROLE":
            repeat {
                offer(.nothing)
                readAccountName()
                offer(.nothing)
            } while accept(",")
        default:
            readNewName()
        }
    }

    /// OR REPLACE, ALGORITHM, DEFINER and SQL SECURITY, in that order, before the kind of object; the kinds that can follow:
    /// `objects` where there were none of them, `defined` after DEFINER, a view after the others.
    private mutating func readDefinitionPrefix(_ objects: KeywordPhrases, defined: KeywordPhrases) -> KeywordPhrases {
        let security: [String] = CompletionKeywords.security.texts
        var kinds = objects
        if word == "OR" {
            next()
            offer(.keywords, ["REPLACE"])
            accept("REPLACE")
            kinds = CompletionKeywords.replacedObjects
            offer(.keywords, kinds.texts + ["ALGORITHM", "DEFINER"] + security)
        }
        if word == "ALGORITHM" {
            next()
            offer(.nothing)
            accept("=")
            offer(.keywords, CompletionKeywords.viewAlgorithms)
            next()
            kinds = CompletionKeywords.views
            offer(.keywords, kinds.texts + ["DEFINER"] + security)
        }
        if word == "DEFINER" {
            next()
            offer(.nothing)
            accept("=")
            offer(.keywords, ["CURRENT_USER"])
            readAccountName()
            if kinds.texts != CompletionKeywords.views.texts { kinds = defined }
            offer(.keywords, kinds.texts + security)
        }
        if word == "SQL", acceptPhrase(CompletionKeywords.security) != nil {
            kinds = CompletionKeywords.views
            offer(.keywords, kinds.texts)
        }
        return kinds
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

    mutating func readNewPath() -> [String] {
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

    // MARK: Indexes

    private mutating func readCreateIndex(_ block: Int, _ kind: IndexKind) {
        offer(.nothing)
        if word != "ON", word != "USING", isName { next() }
        offer(.keywords, kind.isOrdinary ? CompletionKeywords.afterIndexName : ["ON"])
        readIndexMethod()
        offer(.keywords, ["ON"])
        guard accept("ON"), let table = readTable(block, role: .base) else { return }
        offer(.nothing)
        readIndexColumns(table, isSorted: kind.isOrdinary)
        readIndexOptions(kind.options, statementOptions: CompletionKeywords.indexStatementOptions)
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
        offer(.table(.base))
        guard isName else { return }
        let start = index
        let path = readPath(of: .table(.base))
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
        expectBody(of: .function, nesting: .subquery, parent: block)
    }

    private mutating func readCreateRoutine(_ block: Int, isFunction: Bool) {
        readNewName()
        offer(.nothing)
        readParentheses { (reader: inout SyntaxReader) -> Void in reader.readParameters(haveModes: !isFunction) }
        if isFunction {
            offer(.keywords, ["RETURNS"])
            if accept("RETURNS") {
                readDataType(CompletionKeywords.dataTypes)
                if acceptPhrase(CompletionKeywords.characterSetOption) != nil { readCharacterSet(orDefault: false) }
            }
        }
        // A return value may be any expression, a body any statement: the likeliest are offered.
        readRoutineOptions(followers: isFunction ? ["BEGIN", "RETURN"] : ["BEGIN"])
        routine = isFunction ? .function : .procedure
    }

    /// DETERMINISTIC, SQL SECURITY, COMMENT, … up to the body.
    private mutating func readRoutineOptions(followers: [String], options: KeywordPhrases = CompletionKeywords.routineOptions) {
        while true {
            offer(.keywords, followers + options.texts)
            guard !atEnd, word != ";", let option = acceptPhrase(options) else { return }
            if option == "COMMENT" {
                offer(.nothing)
                next()
            }
        }
    }

    private mutating func readParameters(haveModes: Bool) {
        repeat {
            offer(.nothing, haveModes ? CompletionKeywords.parameterModeList : [])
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
    private mutating func expectBody(of routine: Routine, nesting: SQLOutline.Nesting, parent: Int?) {
        statementNesting = (nesting, parent)
        self.routine = routine
        if atEnd { offer(.statementStart, ["BEGIN"] + starters().filter { $0 != "BEGIN" }) }
    }

    /// `ON SCHEDULE EVERY 1 DAY STARTS x ENDS y ON COMPLETION PRESERVE ENABLE COMMENT 'x' DO statement`, in this order.
    private mutating func readEvent(_ block: Int, isNew: Bool) {
        offer(isNew ? .nothing : .keywords)
        if isName { _ = readNewPath() }
        let options: [String] = CompletionKeywords.eventOptions.texts.filter { !isNew || $0 != "RENAME TO" }
        var rest = isNew ? options.filter { $0.hasPrefix("ON SCHEDULE") } : options.filter { $0 != "STARTS" && $0 != "ENDS" }
        while !atEnd, word != ";" {
            let position = index
            let offered = rest
            offer(.keywords, rest)
            let option = acceptPhrase(CompletionKeywords.eventOptions, offering: { offered.contains($0) }) ?? ""
            if let place = options.firstIndex(of: option) {
                let first = option.split(separator: " ").prefix(2)
                rest = options[place...].filter { (other: String) -> Bool in
                    let isSame = other.split(separator: " ").prefix(first.count) == first || Self.areStates(option, other)
                    return !isSame && (option != "ON SCHEDULE AT" || (other != "STARTS" && other != "ENDS"))
                }
            }
            switch option {
            case "DO":
                expectBody(of: .procedure, nesting: .statement, parent: nil)
                return
            case "ON SCHEDULE EVERY":
                readEventInterval(block)
            case "ON SCHEDULE AT", "STARTS", "ENDS":
                var context = ExpressionContext(clause: .other, block: block)
                context.startsItem = false
                context.followers = rest
                readExpression(context)
            case "COMMENT", "RENAME TO":
                offer(.nothing)
                next()
                while accept(".") { next() }
            default:
                if index == position { skipAnything() }
            }
        }
        offer(.keywords, rest)
    }

    /// ENABLE and the ways to DISABLE.
    private static func areStates(_ first: String, _ second: String) -> Bool {
        first.contains("ABLE") && second.contains("ABLE")
    }

    /// `EVERY 1 DAY`, `EVERY '1:30' HOUR_MINUTE`.
    private mutating func readEventInterval(_ block: Int) {
        offer(.operand(CompletionPosition.Operand(clause: .other, startsItem: false)), CompletionKeywords.valueStarters)
        if word == "(" { readCheck(block) } else { next() }
        offer(.intervalUnit, CompletionKeywords.intervalUnits)
        if CompletionKeywords.intervalUnitWords.contains(word) { next() }
    }

    private mutating func readDatabaseOptions(_ options: [String]) {
        var rest = options
        while true {
            offer(.keywords, rest)
            guard !atEnd, word != ";" else { return }
            let position = index
            let offered = rest
            let option = acceptPhrase(CompletionKeywords.alteredDatabaseOptions, offering: { offered.contains($0) }) ?? ""
            if index == position { skipAnything() }
            let group = Self.group(ofOption: option)
            rest.removeAll { Self.group(ofOption: $0) == group }
            offerOptionValue(option)
            accept("=")
            offerOptionValue(option)
            if word != ";" { skipAnything() }
        }
    }

    /// `'a'@'%' IDENTIFIED BY 'x', … REQUIRE SSL PASSWORD EXPIRE`: how each is identified, then what holds for all.
    private mutating func readAccounts(isNew: Bool) {
        var rest: [String] = CompletionKeywords.accountOptions.texts
        repeat {
            offer(.nothing)
            readAccountName()
            while !atEnd, word != ",", word != ";" {
                let position = index
                let offered = rest
                if let option = acceptPhrase(CompletionKeywords.accountOptions, offering: { offered.contains($0) }) {
                    rest = Self.accountOptions(after: option, rest, isNew: isNew)
                    if CompletionKeywords.accountOptionsWithValue.contains(option) { readAccountValue(option) }
                }
                if index == position { skipAnything() }
            }
            offer(.nothing, rest)
        } while accept(",")
    }

    /// The options have an order; only the last of them may be mixed.
    private static func accountOptions(after option: String, _ rest: [String], isNew: Bool) -> [String] {
        if option == "DEFAULT ROLE", !isNew { return [] }
        let order: [String] = CompletionKeywords.accountOptions.texts
        guard let place = order.firstIndex(of: option) else { return rest }
        let later = order[min(place + 1, CompletionKeywords.mixedAccountOptions)...]
        return later.filter { (other: String) -> Bool in
            let isSame = other.split(separator: " ").first == option.split(separator: " ").first
            return !isSame && rest.contains(other) && (isNew || other != "DEFAULT ROLE")
        }
    }

    private mutating func readAccountValue(_ option: String) {
        offer(.nothing)
        next()
        if option == "IDENTIFIED WITH" {
            if word == "BY" || word == "AS" {
                next()
                offer(.nothing)
                next()
            }
        }
    }

    // MARK: ALTER

    mutating func readAlter(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        offer(.keywords, CompletionKeywords.alterObjects.texts)
        let objects = readDefinitionPrefix(CompletionKeywords.alterObjects, defined: CompletionKeywords.alteredDefinitions)
        guard let object = acceptPhrase(objects) else { return }
        switch object {
        case "TABLE", "IGNORE TABLE", "ONLINE TABLE", "TABLE IF EXISTS":
            guard let table = readTable(block, role: .base) else { return }
            readAlterTable(block, table: table)
        case "VIEW":
            offer(.table(.view))
            readViewDefinition(block)
        case "DATABASE", "SCHEMA":
            offer(.database)
            if isName { next() }
            readDatabaseOptions(CompletionKeywords.alteredDatabaseOptions.texts)
        case "PROCEDURE", "FUNCTION":
            offer(object == "PROCEDURE" ? .procedure : .nothing)
            if isName { _ = readPath(of: .procedure) }
            readRoutineOptions(followers: [], options: CompletionKeywords.alteredRoutineOptions)
        case "EVENT":
            readEvent(block, isNew: false)
        case "USER":
            readAccounts(isNew: false)
        default:
            readNewName()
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
            readTableList(block, role: .base, openers: condition, followers: CompletionKeywords.dropBehaviours)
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
            readTable(block, role: .base)
            offer(.keywords, CompletionKeywords.indexStatementOptions)
            readIndexOptions([], statementOptions: CompletionKeywords.indexStatementOptions)
        }
    }

    mutating func readTruncate(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        readTable(block, role: .base, keywords: ["TABLE"])
        if accept("TABLE") { readTable(block, role: .base) }
        offer(.nothing)
    }

    mutating func readRename(_ block: Int) {
        blocks[block].verb = .ddl
        next()
        offer(.keywords, CompletionKeywords.renameObjects.texts)
        guard let object = acceptPhrase(CompletionKeywords.renameObjects), object != "USER" else { return }
        var openers: [String] = CompletionKeywords.ifExists.texts
        repeat {
            readTable(block, role: .target, keywords: openers)
            openers = []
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
        var openers = openers
        repeat {
            readTable(block, role: role, keywords: openers)
            offer(.keywords, followers)
            openers = []
        } while accept(",")
    }
}

import Foundation

/// What a statement starts with, and the statements that are little more than keywords and names.
extension SyntaxReader {
    /// Reads one statement. What encloses others (BEGIN, a trigger's header, SET STATEMENT … FOR) ends before them:
    /// `readStatements` reads each in turn, so statements never nest in the reader.
    mutating func readStatement(_ block: Int) {
        offer(.statementStart, CompletionKeywords.statementStarters)
        let explains: Bool = word == "EXPLAIN" || word == "DESCRIBE" || word == "DESC"
        if explains, !readExplain(block) { return }
        if word == "WITH" {
            readWith(block)
            offer(.keywords, CompletionKeywords.afterCommonTables)
        }
        switch word {
        case "SELECT", "VALUES", "TABLE", "(": readQuery(block)
        case "INSERT": readInsert(block, verb: .insert)
        case "REPLACE": readInsert(block, verb: .replace)
        case "UPDATE": readUpdate(block)
        case "DELETE": readDelete(block)
        case "CREATE": readCreate(block)
        case "ALTER": readAlter(block)
        case "DROP": readDrop(block)
        case "TRUNCATE": readTruncate(block)
        case "RENAME": readRename(block)
        case "LOAD": readLoad(block)
        default:
            if !readAdministration(block) { readRoutineStatement(block) }
        }
    }

    /// Statements about the server, the session and its tables; `false` when this is none.
    private mutating func readAdministration(_ block: Int) -> Bool {
        switch word {
        case "ANALYZE", "OPTIMIZE", "CHECK", "CHECKSUM", "REPAIR": readMaintenance(block)
        case "SHOW": readShow(block)
        case "SET": readSet(block)
        case "USE":
            next()
            offer(.database)
            next()
        case "CALL": readCallStatement(block)
        case "LOCK", "UNLOCK": readLock(block)
        case "FLUSH": readFlush(block)
        case "GRANT", "REVOKE": readGrant(block)
        case "START": readPhrases(CompletionKeywords.startTargets)
        case "STOP": readPhrases(CompletionKeywords.stopTargets)
        case "KILL": readPhrases(CompletionKeywords.killTargets)
        case "COMMIT": readPhrases(CompletionKeywords.commitOptions)
        case "ROLLBACK": readPhrases(CompletionKeywords.rollbackOptions)
        case "RELEASE": readPhrases(KeywordPhrases("SAVEPOINT"))
        case "SAVEPOINT", "PREPARE", "EXECUTE", "DEALLOCATE", "XA", "RESET", "PURGE", "CHANGE", "INSTALL", "UNINSTALL", "SHUTDOWN", "HELP":
            readPhrases(KeywordPhrases(""))
        case "HANDLER":
            next()
            readTable(block, role: .target)
            offer(.keywords, ["OPEN", "READ", "CLOSE"])
            skipStatement()
        case "DO": readDo(block)
        default: return false
        }
        return true
    }

    /// A verb, one of `phrases`, and whatever follows, of which nothing is known.
    private mutating func readPhrases(_ phrases: KeywordPhrases) {
        next()
        offer(phrases.texts.isEmpty ? .nothing : .keywords, phrases.texts)
        _ = acceptPhrase(phrases)
        offer(.nothing)
        skipStatement()
        offer(.nothing)
    }

    private mutating func skipStatement() {
        while !atEnd, word != ";", !startsStatement { next() }
    }

    // MARK: EXPLAIN

    /// EXPLAIN or DESCRIBE with its options, or the table it describes; whether a statement to explain follows.
    private mutating func readExplain(_ block: Int) -> Bool {
        next()
        offer(.explainTarget, CompletionKeywords.explainable)
        let hasOptions = readExplainOptions()
        if hasOptions || word == "TABLE" || word == "WITH" || word == "REPLACE" || startsStatement || startsQueryTerm {
            offer(.keywords, CompletionKeywords.explained)
            return true
        }
        if accept("FOR") {
            offer(.keywords, ["CONNECTION"])
        } else if let path = readTable(block, role: .target) {
            offer(.column(.ddl(table: path), listed: []))
        }
        skipStatement()
        return false
    }

    /// ANALYZE, EXTENDED, PARTITIONS, FORMAT = …, INTO @x; whether there were any.
    private mutating func readExplainOptions() -> Bool {
        var hasOptions = false
        while true {
            switch word {
            case "ANALYZE", "EXTENDED", "PARTITIONS":
                // `DESCRIBE partitions` is a table.
                guard hasOptions || word == "ANALYZE" || !source.isLast(index) else { return false }
                next()
                offer(.keywords, CompletionKeywords.explained + ["FORMAT=JSON"])
            case "FORMAT":
                next()
                offer(.nothing)
                accept("=")
                offer(.keywords, CompletionKeywords.explainFormats)
                next()
                offer(.keywords, CompletionKeywords.explained)
            case "INTO":
                next()
                offer(.nothing)
                next()
                offer(.keywords, CompletionKeywords.explained)
            default:
                return hasOptions
            }
            hasOptions = true
        }
    }

    // MARK: Tables

    /// ANALYZE [LOCAL] TABLE a, b; MariaDB's `ANALYZE SELECT …` explains a statement.
    private mutating func readMaintenance(_ block: Int) {
        let verb = word
        next()
        offer(.keywords, CompletionKeywords.maintenanceTargets.texts + (verb == "ANALYZE" ? CompletionKeywords.explained : []))
        if acceptPhrase(CompletionKeywords.maintenanceTargets) != nil {
            readTableList(block, role: .target, followers: CompletionKeywords.afterMaintained[verb] ?? [])
            if accept("UPDATE") || accept("DROP") { readHistogram(block) }
            skipStatement()
        } else if verb == "ANALYZE" {
            _ = readExplainOptions()
        }
    }

    /// `UPDATE HISTOGRAM ON a, b WITH 10 BUCKETS`.
    private mutating func readHistogram(_ block: Int) {
        offer(.keywords, ["HISTOGRAM ON"])
        accept("HISTOGRAM")
        offer(.keywords, ["ON"])
        guard accept("ON") else { return }
        var path: [String] = []
        if case let .table(table)? = blocks[block].sources.first?.kind { path = table }
        var names: [String] = []
        repeat {
            offer(.column(.ddl(table: path), listed: names))
            if let name = acceptName() { names.append(name) }
            offer(.keywords, ["WITH", "USING DATA"])
        } while accept(",")
    }

    private mutating func readLock(_ block: Int) {
        let verb = word
        next()
        let targets = verb == "LOCK" ? CompletionKeywords.lockTargets : CompletionKeywords.unlockTargets
        offer(.keywords, targets.texts)
        let target = acceptPhrase(targets)
        guard verb == "LOCK", target == "TABLES" || target == "TABLE" else {
            offer(.nothing)
            return
        }
        repeat {
            guard let path = readTable(block, role: .target) else { return }
            offer(.tableAlias(path: path), CompletionKeywords.lockModes.texts + ["AS"])
            if accept("AS") { offer(.tableAlias(path: path)) }
            if !CompletionKeywords.lockModes.starts.contains(word), isName { next() }
            offer(.keywords, CompletionKeywords.lockModes.texts)
            _ = acceptPhrase(CompletionKeywords.lockModes)
            offer(.nothing)
        } while accept(",")
    }

    private mutating func readFlush(_ block: Int) {
        next()
        offer(.keywords, CompletionKeywords.flushTargets.texts)
        while word == "LOCAL" || word == "NO_WRITE_TO_BINLOG" {
            next()
            offer(.keywords, CompletionKeywords.flushTargets.texts)
        }
        switch acceptPhrase(CompletionKeywords.flushTargets) {
        case "TABLES", "TABLE":
            readTableList(block, role: .target, followers: CompletionKeywords.afterFlushTable.texts)
            _ = acceptPhrase(CompletionKeywords.afterFlushTable)
        default:
            break
        }
        skipStatement()
        offer(.nothing)
    }

    // MARK: Privileges

    /// `GRANT SELECT (a), INSERT ON db.t TO user`.
    private mutating func readGrant(_ block: Int) {
        let isGrant = word == "GRANT"
        next()
        offer(.keywords, CompletionKeywords.privileges.texts)
        while !atEnd, word != "ON", word != "TO", word != ";" {
            if accept(",") {
                offer(.keywords, CompletionKeywords.privileges.texts)
            } else {
                if acceptPhrase(CompletionKeywords.privileges) == nil, !atEnd { skipAnything() }
                offer(.keywords, isGrant ? ["ON", "TO"] : ["ON", "FROM"])
            }
        }
        let followers = isGrant ? CompletionKeywords.afterGrantObject : CompletionKeywords.afterRevokeObject
        if accept("ON") {
            readGrantObject(block)
            offer(.keywords, followers)
        }
        next()
        offer(.nothing)
        next()
        while !atEnd, word != ";", isGrant ? !CompletionKeywords.grantOptions.starts.contains(word) : true { next() }
        offer(.keywords, isGrant ? CompletionKeywords.grantOptions.texts : [])
        _ = acceptPhrase(CompletionKeywords.grantOptions)
        offer(.nothing)
        skipStatement()
    }

    private mutating func readGrantObject(_ block: Int) {
        offer(.table(.target), CompletionKeywords.grantObjects)
        switch word {
        case "PROCEDURE", "FUNCTION":
            let isProcedure = word == "PROCEDURE"
            next()
            offer(isProcedure ? .procedure : .nothing)
            if isName { _ = readPath(of: .procedure) }
        default:
            accept("TABLE")
            readTable(block, role: .target)
            // `db.*`, `*.*`
            while word == "*" || word == "." { next() }
        }
    }

    // MARK: SHOW

    private mutating func readShow(_ block: Int) {
        next()
        offer(.keywords, CompletionKeywords.showTargets.texts)
        guard let target = acceptPhrase(CompletionKeywords.showTargets) else { return }
        let words = target.split(separator: " ").map(String.init)
        if words.first == "CREATE" {
            readShowCreate(words.last ?? "", block)
        } else if words.last == "FROM" || words.last == "IN" {
            readTableOfShow(block)
        } else if target == "ENGINE" {
            offer(.engine)
            next()
            offer(.keywords, CompletionKeywords.engineReports)
            skipStatement()
        } else if target == "GRANTS FOR" {
            offer(.keywords, ["CURRENT_USER"])
            skipStatement()
        } else if target == "WARNINGS" || target == "ERRORS" {
            offer(.keywords, ["LIMIT"])
            if word == "LIMIT" { readLimit(followers: []) }
        } else if CompletionKeywords.showsOfDatabase.contains(target) || CompletionKeywords.showsWithFilter.contains(target) {
            readShowFilters(block, listsObjects: CompletionKeywords.showsOfDatabase.contains(target))
        }
        offer(.nothing)
        skipStatement()
    }

    private mutating func readShowCreate(_ object: String, _ block: Int) {
        switch object {
        case "TABLE": readTable(block, role: .target, keywords: [])
        case "VIEW": readTable(block, role: .view)
        case "DATABASE", "SCHEMA":
            offer(.database, CompletionKeywords.ifNotExists.texts)
            next()
        case "PROCEDURE":
            offer(.procedure)
            if isName { _ = readPath(of: .procedure) }
        default: break
        }
        offer(.nothing)
        skipStatement()
    }

    /// `SHOW COLUMNS FROM |t [FROM db] [LIKE …]`.
    private mutating func readTableOfShow(_ block: Int) {
        offer(.table(.target))
        if isName { _ = readPath(of: .table(.target)) }
        readShowFilters(block, listsObjects: true)
    }

    /// `[FROM db] [LIKE 'x' | WHERE …]`.
    private mutating func readShowFilters(_ block: Int, listsObjects: Bool) {
        offer(.keywords, listsObjects ? CompletionKeywords.showDatabases : CompletionKeywords.showFilters)
        if listsObjects, accept("FROM") || accept("IN") {
            offer(.database)
            if isName { next() }
            offer(.keywords, CompletionKeywords.showFilters)
        }
        if accept("LIKE") {
            offer(.nothing)
            next()
        } else if word == "WHERE" {
            readCondition(.where, block, followers: [])
        }
        offer(.nothing)
        skipStatement()
    }

    // MARK: SET

    private mutating func readSet(_ block: Int) {
        next()
        offer(.keywords, CompletionKeywords.setScopes.texts)
        switch acceptPhrase(CompletionKeywords.setScopes) {
        case "NAMES":
            readCharacterSet()
            offer(.keywords, CompletionKeywords.setNamesOptions)
            if accept("COLLATE") { readCollation() }
            offer(.nothing)
        case "CHARACTER SET", "CHARSET":
            readCharacterSet()
            offer(.nothing)
        case let scope? where scope.hasSuffix("ISOLATION LEVEL"):
            offer(.keywords, CompletionKeywords.isolationLevels.texts)
            _ = acceptPhrase(CompletionKeywords.isolationLevels)
            offer(.nothing)
        case let scope? where scope.hasSuffix("READ ONLY") || scope.hasSuffix("READ WRITE"):
            offer(.nothing)
        case "PASSWORD":
            offer(.keywords, ["FOR"])
        case let scope:
            readVariables(block, hasScope: scope != nil)
            if accept("FOR") {
                offer(.statementStart, CompletionKeywords.statementStarters)
                return
            }
        }
        skipStatement()
        offer(.nothing)
    }

    /// `a = 1, @@session.b = 2`; `SET STATEMENT a = 1 FOR statement`.
    private mutating func readVariables(_ block: Int, hasScope: Bool) {
        var hasScope = hasScope
        var context = ExpressionContext(clause: .other, block: block)
        context.startsItem = false
        context.openers = CompletionKeywords.settingValues
        repeat {
            if !hasScope {
                offer(.keywords, CompletionKeywords.setScopes.texts)
                _ = acceptPhrase(CompletionKeywords.setScopes)
            }
            hasScope = false
            offer(.nothing)
            if isName { _ = readPath(of: .column) } else if source.kind(at: index) == .variable { next() }
            offer(.nothing)
            guard accept("=") || accept(":=") else { return }
            readExpression(context)
            if CompletionKeywords.settingWords.contains(word) { next() }
        } while accept(",")
    }

    // MARK: CALL, DO

    private mutating func readCallStatement(_ block: Int) {
        next()
        offer(.procedure)
        guard isName else { return }
        _ = readPath(of: .procedure)
        offer(.nothing)
        var context = ExpressionContext(clause: .call, block: block)
        context.startsItem = false
        readParentheses { (reader: inout SyntaxReader) -> Void in reader.readQueryOrList(context) }
        offer(.nothing)
    }

    private mutating func readDo(_ block: Int) {
        next()
        // `WHILE … DO`: a statement follows.
        guard !startsStatement else { return }
        readExpressionList(ExpressionContext(clause: .other, block: block))
    }

    // MARK: Routine bodies

    /// The statements of stored routines. What encloses others ends before them: each is read as a statement of its own.
    private mutating func readRoutineStatement(_ block: Int) {
        var context = ExpressionContext(clause: .other, block: block)
        switch word {
        case "BEGIN":
            next()
            offer(.statementStart, CompletionKeywords.beginTargets.texts + CompletionKeywords.statementStarters)
            if acceptPhrase(CompletionKeywords.beginTargets) != nil { offer(.statementStart, CompletionKeywords.statementStarters) }
        case "IF", "ELSEIF", "WHILE", "UNTIL", "CASE", "WHEN", "RETURN":
            let ending = word == "WHILE" ? "DO" : "THEN"
            let isCase = word == "CASE"
            next()
            context.followers = isCase ? ["WHEN"] : [ending]
            readExpression(context)
            if accept(ending) { offer(.statementStart, CompletionKeywords.statementStarters) }
        case "THEN", "ELSE", "LOOP", "REPEAT":
            next()
            offer(.statementStart, CompletionKeywords.statementStarters)
        case "END":
            next()
            offer(.keywords, ["IF", "CASE", "WHILE", "LOOP", "REPEAT"])
            if ["IF", "CASE", "WHILE", "LOOP", "REPEAT"].contains(word) { next() }
            offer(.nothing)
        case "DECLARE": readDeclare(block)
        case "FETCH":
            while !atEnd, word != ";" { next() }
            offer(.nothing)
        default:
            // `label:`
            if isName, word(after: 1) == ":" {
                next()
                next()
                offer(.statementStart, CompletionKeywords.statementStarters)
            }
        }
    }

    /// `DECLARE a, b INT DEFAULT 0`, `DECLARE c CURSOR FOR SELECT …`, `DECLARE EXIT HANDLER FOR … statement`.
    private mutating func readDeclare(_ block: Int) {
        next()
        offer(.keywords, ["EXIT HANDLER FOR", "CONTINUE HANDLER FOR"])
        if (word == "EXIT" || word == "CONTINUE"), word(after: 1) == "HANDLER" || source.isLast(index) {
            next()
            offer(.keywords, ["HANDLER FOR"])
            accept("HANDLER")
            offer(.keywords, ["FOR"])
            accept("FOR")
            offer(.keywords, ["NOT FOUND", "SQLEXCEPTION", "SQLWARNING", "SQLSTATE"])
            while !atEnd, word != ";", word != "BEGIN", word != "SET", !startsStatement { next() }
            return
        }
        while acceptName() != nil, accept(",") {}
        if accept("CURSOR") {
            offer(.keywords, ["FOR"])
            accept("FOR")
            offer(.keywords, ["SELECT", "WITH"])
            if word == "WITH" || startsQueryTerm { readQuery(block) }
            return
        }
        readDataType(["CURSOR FOR"] + CompletionKeywords.dataTypes)
        offer(.keywords, ["DEFAULT"])
        if accept("DEFAULT") {
            var context = ExpressionContext(clause: .other, block: block)
            context.startsItem = false
            readExpression(context)
        }
    }
}

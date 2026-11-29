import Foundation

/// ALTER TABLE.
extension SyntaxReader {
    mutating func readAlterTable(_ block: Int, table: [String]) {
        var isFirst = true
        repeat {
            // Some actions stand alone.
            let isAlone = isFirst
            let allows: (String) -> Bool = { isAlone || !CompletionKeywords.loneAlterations.contains($0) }
            if atEnd {
                let actions = CompletionKeywords.alterTableActions.texts.filter(allows)
                let options = CompletionKeywords.tableOptions.texts.filter { $0 != "WITH SYSTEM VERSIONING" }
                offer(.keywords, actions + options + (isAlone ? ["PARTITION BY"] : []))
            }
            let position = index
            if let action = acceptPhrase(CompletionKeywords.alterTableActions, offering: allows) {
                readAlteration(action, block, table: table)
            } else if word == "PARTITION" {
                readPartitioning(block, table: table)
            } else if CompletionKeywords.tableOptions.starts.contains(word) {
                _ = readTableOption()
            }
            if index == position { next() }
            skipElement()
            isFirst = false
        } while accept(",")
    }

    private mutating func readAlteration(_ action: String, _ block: Int, table: [String]) {
        let words = action.split(separator: " ").map(String.init)
        let object = words.count > 1 ? words[1] : ""
        switch words.first ?? "" {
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
        case "ALTER": readAlterPart(object, block, table: table)
        case "CONVERT":
            readCharacterSet()
            offer(.keywords, ["COLLATE"])
            if accept("COLLATE") { readCollation() }
        case "ORDER": readRowOrder(table)
        case "REORGANIZE":
            repeat {
                offer(.nothing)
                if isName { next() }
                offer(.keywords, ["INTO"])
            } while accept(",")
            if accept("INTO") { readPartitions() }
        case "ALGORITHM", "LOCK":
            offerOptionValue(action)
            accept("=")
            offerOptionValue(action)
            next()
        default:
            offer(.nothing)
        }
        offer(.nothing)
    }

    /// `ORDER BY a DESC, b`: names of columns, no expressions.
    private mutating func readRowOrder(_ table: [String]) {
        var names: [String] = []
        repeat {
            offer(.column(.ddl(table: table), listed: names))
            guard isName else { return }
            if let name = readPath(of: .column).parts.last { names.append(name) }
            offer(.keywords, CompletionKeywords.sortDirections)
            if word == "ASC" || word == "DESC" { next() }
            offer(.nothing)
        } while accept(",")
    }

    private mutating func readAlteredColumn(_ block: Int, table: [String]) {
        guard isName else { return }
        _ = readPath(of: .column)
        readColumnDefinition(block, table: table, takesReference: false, places: CompletionKeywords.columnPlaces)
    }

    /// ADD [COLUMN] name …, ADD [COLUMN] (a …, b …), ADD INDEX …, ADD CONSTRAINT ….
    private mutating func readAdd(_ object: String, _ block: Int, table: [String]) {
        switch object {
        case "", "COLUMN", "COLUMN IF NOT EXISTS":
            offer(object.isEmpty ? .keywords : .nothing)
            if word == "(" {
                readTableElements(block, table: table)
            } else if isName {
                next()
                readColumnDefinition(block, table: table, places: CompletionKeywords.columnPlaces)
            }
        case "PARTITION":
            offer(.keywords, ["PARTITIONS"])
            if word == "(" { readPartitions() }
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

    private mutating func readAlterPart(_ object: String, _ block: Int, table: [String]) {
        switch object {
        case "", "COLUMN":
            offer(.column(.ddl(table: table), listed: []))
            guard isName else { return }
            next()
            offer(.keywords, CompletionKeywords.alterColumnActions.texts)
            if acceptPhrase(CompletionKeywords.alterColumnActions) == "SET DEFAULT" { readDefault(CompletionKeywords.alterColumnDefaults, block) }
        case "INDEX":
            offer(.index(table: table))
            guard isName else { return }
            next()
            offer(.keywords, CompletionKeywords.alterIndexActions)
        case "CHECK", "CONSTRAINT":
            offer(.nothing)
            if isName { next() }
            offer(.keywords, CompletionKeywords.enforcements)
        default:
            offer(.nothing)
        }
    }
}

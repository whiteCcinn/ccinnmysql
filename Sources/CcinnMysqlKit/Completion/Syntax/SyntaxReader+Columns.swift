import Foundation

/// What of a column's definition has been read: it says which attributes can still follow.
struct ColumnAttributes {
    /// Where its type has been read.
    private enum Stage: Comparable { case type, collation, attributes }

    /// The first word of its type.
    let type: String
    /// REFERENCES may end it: not in MODIFY and CHANGE.
    let takesReference: Bool
    /// FIRST and AFTER, where a column gets a place.
    let places: [String]
    private var stage = Stage.type
    private var written: Set<String> = []
    private var last = ""

    init(type: String, takesReference: Bool, places: [String]) {
        self.type = type
        self.takesReference = takesReference
        self.places = places
    }

    mutating func add(_ attribute: String) {
        written.insert(Self.group(of: attribute))
        last = attribute
        switch Self.group(of: attribute) {
        case "SIGN", "ZEROFILL", "CHARSET", "BINARY": break
        case "COLLATE": stage = max(stage, .collation)
        default: stage = .attributes
        }
    }

    /// What can follow the attribute read last.
    var followers: [String] {
        let direct: [String] = switch last {
        case "CHECK": CompletionKeywords.enforcements
        case "GENERATED ALWAYS AS", "AS": CompletionKeywords.generatedKinds
        default: []
        }
        return direct + CompletionKeywords.columnAttributes.texts.filter { !direct.contains($0) && allows($0) } + places
    }

    func allows(_ attribute: String) -> Bool {
        let group = Self.group(of: attribute)
        switch group {
        case "ENFORCED": return last == "CHECK"
        case "KIND": return last == "GENERATED ALWAYS AS" || last == "AS"
        case "CHECK", "CONSTRAINT": return true
        default: break
        }
        guard !written.contains(group) else { return false }
        switch group {
        case "SIGN", "ZEROFILL": return stage == .type && CompletionKeywords.numericTypes.contains(type)
        case "CHARSET", "BINARY": return stage == .type && CompletionKeywords.textTypes.contains(type)
        case "GENERATED": return stage < .attributes
        case "DEFAULT": return !written.contains("GENERATED") && !written.contains("AUTO_INCREMENT")
        case "AUTO_INCREMENT": return !written.contains("GENERATED") && !written.contains("DEFAULT")
        case "ON UPDATE": return !written.contains("GENERATED")
        case "REFERENCES": return takesReference
        default: return true
        }
    }

    /// Attributes of one group exclude each other.
    private static func group(of attribute: String) -> String {
        switch attribute {
        case "NULL", "NOT NULL": "NULL"
        case "DEFAULT", "DEFAULT CURRENT_TIMESTAMP": "DEFAULT"
        case "ON UPDATE", "ON UPDATE CURRENT_TIMESTAMP": "ON UPDATE"
        case "PRIMARY KEY", "KEY": "PRIMARY KEY"
        case "UNIQUE KEY", "UNIQUE": "UNIQUE"
        case "SIGNED", "UNSIGNED": "SIGN"
        case "CHARACTER SET", "CHARSET": "CHARSET"
        case "GENERATED ALWAYS AS", "AS": "GENERATED"
        case "STORED", "VIRTUAL", "PERSISTENT": "KIND"
        case "ENFORCED", "NOT ENFORCED": "ENFORCED"
        case "VISIBLE", "INVISIBLE": "VISIBLE"
        case "WITH SYSTEM VERSIONING", "WITHOUT SYSTEM VERSIONING": "SYSTEM VERSIONING"
        default: attribute
        }
    }
}

extension SyntaxReader {
    /// The type and the attributes of a column whose name has been read. `places` may end it: FIRST, AFTER.
    mutating func readColumnDefinition(_ block: Int, table: [String], takesReference: Bool = true, places: [String] = []) {
        let type = readDataType(CompletionKeywords.dataTypes)
        var attributes = ColumnAttributes(type: type, takesReference: takesReference, places: places)
        while true {
            if atEnd { offer(.keywords, attributes.followers) }
            guard !atEnd, word != ",", word != ")", word != ";" else { return }
            let position = index
            if !places.isEmpty, word == "AFTER" || word == "FIRST" { return readPlace(table) }
            if let attribute = acceptPhrase(CompletionKeywords.columnAttributes, offering: { attributes.allows($0) }) {
                attributes.add(attribute)
                if attribute == "REFERENCES" {
                    readReference(followers: places)
                    if !places.isEmpty { readPlace(table) }
                    return
                }
                readValue(of: attribute, block)
            }
            if index == position { skipAnything() }
        }
    }

    /// FIRST or `AFTER name`.
    private mutating func readPlace(_ table: [String]) {
        if accept("AFTER") {
            offer(.column(.ddl(table: table), listed: []))
            if isName { _ = readPath(of: .column) }
        } else {
            accept("FIRST")
        }
        offer(.nothing)
    }

    private mutating func readValue(of attribute: String, _ block: Int) {
        switch attribute {
        case "DEFAULT":
            readDefault(CompletionKeywords.columnDefaults, block)
        case "DEFAULT CURRENT_TIMESTAMP", "ON UPDATE CURRENT_TIMESTAMP":
            skipParentheses()
        case "ON UPDATE":
            // NOW(), LOCALTIME, …
            offer(.nothing)
            next()
            skipParentheses()
        case "COMMENT", "SRID":
            offer(.nothing)
            next()
        case "COLLATE":
            readCollation()
        case "CHARACTER SET", "CHARSET":
            readCharacterSet(orDefault: false)
        case "GENERATED ALWAYS AS", "AS", "CHECK":
            offer(.nothing)
            readCheck(block)
        case "COLUMN_FORMAT":
            offer(.keywords, ["FIXED", "DYNAMIC", "DEFAULT"])
            next()
        case "STORAGE":
            offer(.keywords, ["DISK", "MEMORY"])
            next()
        case "CONSTRAINT":
            offer(.keywords, ["CHECK"])
            if word != "CHECK", isName { next() }
            offer(.keywords, ["CHECK"])
        default:
            break
        }
    }

    /// The value after DEFAULT: a literal with its sign, a function, or an expression in parentheses.
    mutating func readDefault(_ values: [String], _ block: Int) {
        offer(.keywords, values)
        if word == "(" { return readCheck(block) }
        if word == "-" || word == "+" { next() }
        offer(.nothing)
        next()
        // `_utf8mb4'x'`, `DATE '2024-01-01'`
        if source.isString(at: index) { next() }
        skipParentheses()
    }

    /// `(condition)` of a CHECK, `(expression)` of a generated column.
    mutating func readCheck(_ block: Int) {
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.readQueryOrList(ExpressionContext(clause: .other, block: block))
        }
    }

    /// `REFERENCES t (a) MATCH FULL ON DELETE CASCADE ON UPDATE SET NULL`, from the table on.
    mutating func readReference(followers: [String] = []) {
        offer(.table(.base))
        guard isName else { return }
        let path = readPath(of: .table(.base)).parts
        _ = readNames { (names: [String]) -> CompletionPosition.Slot in .column(.ddl(table: path), listed: names) }
        var options: [String] = CompletionKeywords.referenceOptions.texts
        while true {
            offer(.keywords, options + followers)
            let offered = options
            guard let option = acceptPhrase(CompletionKeywords.referenceOptions, offering: { offered.contains($0) }) else { return }
            options.removeAll { $0 == option || $0.hasPrefix("MATCH") }
            guard option.hasPrefix("ON") else { continue }
            offer(.keywords, CompletionKeywords.referenceActions.texts)
            _ = acceptPhrase(CompletionKeywords.referenceActions)
        }
    }
}

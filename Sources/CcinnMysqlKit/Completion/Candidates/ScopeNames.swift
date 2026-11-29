import Foundation

/// How the columns of the visible sources are named at one position: which names need a qualifier, and which one.
struct ScopeNames {
    let sources: [ScopeSource]
    let merged: MergedColumns
    private let context: CompletionContext
    /// How many sources of each level have a column, by lower-cased name.
    private let counts: [Int: [String: Int]]
    private let qualifiers: [String?]
    /// The same unquoted, to be read.
    private let displays: [String?]

    init(_ sources: [ScopeSource], in context: CompletionContext) {
        self.sources = sources
        self.context = context
        let merged = MergedColumns(of: sources, in: context)
        self.merged = merged
        var counts: [Int: [String: Int]] = [:]
        for (index, source) in sources.enumerated() {
            for column in source.columns.list where !merged.hides(column.key, ofSource: index) {
                counts[source.level, default: [:]][column.key, default: 0] += 1
            }
        }
        self.counts = counts
        let paths = Self.qualifiers(of: sources)
        qualifiers = paths.map { (path: [String]?) -> String? in path.map(context.qualified) }
        displays = paths.map { (path: [String]?) -> String? in path?.joined(separator: ".") }
    }

    /// The alias or table name; with its database where another source of the block has that name.
    private static func qualifiers(of sources: [ScopeSource]) -> [[String]?] {
        var uses: [String: Int] = [:]
        func key(_ source: ScopeSource) -> String? { source.qualifier.map { "\(source.level)\u{1F}\($0.lowercased())" } }
        for source in sources {
            if let key = key(source) { uses[key, default: 0] += 1 }
        }
        return sources.map { (source: ScopeSource) -> [String]? in
            guard let qualifier = source.qualifier, let key = key(source) else { return nil }
            if uses[key, default: 0] > 1, source.outline.alias == nil, case let .table(path) = source.outline.kind, path.count >= 2 {
                return Array(path.suffix(2))
            }
            return [qualifier]
        }
    }

    /// What to call source `index` in a list.
    func display(ofSource index: Int) -> String? { displays.indices.contains(index) ? displays[index] : nil }

    /// Nothing names column `key` of source `index`: a nearer source has its name, and a nearer one its qualifier.
    func isHidden(_ key: String, ofSource index: Int) -> Bool {
        guard sources.indices.contains(index), sources[index].level > 0 else { return false }
        let source = sources[index]
        guard counts.contains(where: { $0.key < source.level && $0.value[key] != nil }) else { return false }
        guard let qualifier = source.qualifier else { return true }
        return sources.contains { $0.level < source.level && $0.isNamed(qualifier) }
    }

    func qualifier(ofSource index: Int) -> String? { qualifiers.indices.contains(index) ? qualifiers[index] : nil }

    /// Without a qualifier, column `key` of source `index` would name none or several, or another one.
    func isAmbiguous(_ key: String, ofSource index: Int) -> Bool {
        guard sources.indices.contains(index) else { return false }
        let level = sources[index].level
        if (counts[level]?[key] ?? 0) > 1 { return true }
        // A source nearer to the position has it too.
        return counts.contains { $0.key < level && $0.value[key] != nil }
    }

    /// Column `name` of source `index` as it goes in. `qualifies` is off where the grammar takes plain columns.
    func written(_ column: ScopeColumn, ofSource index: Int, qualifies: Bool = true) -> String {
        let name = context.written(column.name)
        guard qualifies, let qualifier = qualifier(ofSource: index) else { return name }
        switch context.options.qualification {
        case .never: return name
        case .always: return qualifier + "." + name
        case .whenAmbiguous: return isAmbiguous(column.key, ofSource: index) ? qualifier + "." + name : name
        }
    }

    /// The column `path` names (`city`, `o.city`, `shop.orders.city`): the place of its source and itself.
    func resolve(_ path: [String]) -> (source: Int, column: ScopeColumn)? {
        guard let name = path.last?.lowercased() else { return nil }
        let qualifier = Array(path.dropLast())
        for (index, source) in sources.enumerated() where qualifier.isEmpty || CompletionScope.names(source.outline, qualifier) {
            if let column = source.columns.column(withKey: name) { return (index, column) }
            // The innermost source of that name hides the others.
            if !qualifier.isEmpty { return nil }
        }
        return nil
    }
}

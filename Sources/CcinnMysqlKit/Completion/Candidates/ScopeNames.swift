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
    /// The level of the nearest source of each qualifier (lower-cased).
    private let nearestLevels: [String: Int]
    /// The places of the sources by their qualifier (lower-cased), innermost first.
    private let placesByQualifier: [String: [Int]]
    /// The first place of every column set, innermost first.
    private let distinctPlaces: [Int]

    init(_ sources: [ScopeSource], in context: CompletionContext) {
        self.sources = sources
        self.context = context
        let merged = MergedColumns(of: sources, in: context)
        self.merged = merged
        counts = Self.counts(of: sources, merged)
        var nearest: [String: Int] = [:]
        for source in sources {
            guard let qualifier = source.qualifier?.lowercased() else { continue }
            nearest[qualifier] = min(nearest[qualifier] ?? source.level, source.level)
        }
        nearestLevels = nearest
        placesByQualifier = Dictionary(grouping: sources.indices) { sources[$0].qualifier?.lowercased() ?? "" }
        var seen = Set<ObjectIdentifier>()
        distinctPlaces = sources.indices.filter { seen.insert(ObjectIdentifier(sources[$0].columns)).inserted }
        let paths = Self.qualifiers(of: sources)
        qualifiers = paths.map { (path: [String]?) -> String? in path.map(context.qualified) }
        displays = paths.map { (path: [String]?) -> String? in path?.joined(separator: ".") }
    }

    /// Sources that share their columns are counted together: a statement may read one wide table a thousand times.
    private static func counts(of sources: [ScopeSource], _ merged: MergedColumns) -> [Int: [String: Int]] {
        struct Use {
            let columns: ScopeColumns
            var count = 0
        }
        var uses: [Int: [ObjectIdentifier: Use]] = [:]
        for source in sources {
            uses[source.level, default: [:]][ObjectIdentifier(source.columns), default: Use(columns: source.columns)].count += 1
        }
        var counts: [Int: [String: Int]] = [:]
        for (level, uses) in uses {
            var names: [String: Int] = [:]
            for use in uses.values {
                for column in use.columns.list { names[column.key, default: 0] += use.count }
            }
            counts[level] = names
        }
        for (index, source) in sources.enumerated() {
            for key in merged.keysHidden(ofSource: index) where source.columns.column(withKey: key) != nil {
                counts[source.level]?[key, default: 1] -= 1
            }
        }
        return counts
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
        guard isNearer(key, than: source.level) else { return false }
        guard let qualifier = source.qualifier else { return true }
        return (nearestLevels[qualifier.lowercased()] ?? source.level) < source.level
    }

    func qualifier(ofSource index: Int) -> String? { qualifiers.indices.contains(index) ? qualifiers[index] : nil }

    /// Without a qualifier, column `key` of source `index` would name none or several, or another one.
    func isAmbiguous(_ key: String, ofSource index: Int) -> Bool {
        guard sources.indices.contains(index) else { return false }
        let level = sources[index].level
        if (counts[level]?[key] ?? 0) > 1 { return true }
        // A source nearer to the position has it too.
        return isNearer(key, than: level)
    }

    /// A source of a block inside the one at `level` has the column.
    private func isNearer(_ key: String, than level: Int) -> Bool {
        counts.contains { $0.key < level && ($0.value[key] ?? 0) > 0 }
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
        guard let own = qualifier.last else {
            return distinctPlaces.lazy.compactMap { place in sources[place].columns.column(withKey: name).map { (place, $0) } }.first
        }
        // The innermost source of that name hides the others.
        let place = placesByQualifier[own.lowercased()]?.first { CompletionScope.names(sources[$0].outline, qualifier) }
        return place.flatMap { place in sources[place].columns.column(withKey: name).map { (place, $0) } }
    }

    /// A source of the block itself has the column.
    func isOwnColumn(_ name: String) -> Bool {
        let key = name.lowercased()
        return distinctPlaces.contains { sources[$0].level == 0 && sources[$0].columns.column(withKey: key) != nil }
    }
}

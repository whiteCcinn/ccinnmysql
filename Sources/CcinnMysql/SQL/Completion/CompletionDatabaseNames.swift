import Foundation

/// The databases a server lists, and which of them a name in a statement means. On a server with
/// lower_case_table_names=0 several can differ only by letter case; completion keys are lower-cased, so each of those
/// gets a cache name of its own.
struct CompletionDatabaseNames: Equatable {
    /// As the server lists them.
    let all: [String]
    /// Names that differ only by letter case, by lower-cased name.
    let ambiguous: [String: [String]]
    /// By lower-cased name, in the server's order.
    private let spellings: [String: [String]]
    private static let separator: Character = "\u{1F}"

    init(_ names: [String]) {
        all = names
        spellings = Dictionary(grouping: names) { $0.lowercased() }
        ambiguous = spellings.filter { $0.value.count > 1 }
    }

    func contains(_ name: String) -> Bool { spellings[name.lowercased()]?.contains(name) ?? false }

    /// The listed databases `name` may mean.
    func matching(_ name: String) -> [String] { spellings[name.lowercased()] ?? [] }

    /// The listed database `name` means: exactly that, else in another letter case.
    func listed(_ name: String) -> String? {
        let candidates = matching(name)
        return candidates.contains(name) ? name : candidates.first
    }

    /// What a lower-cased name means in a tab whose database is `current`: that one, else the first listed; the name
    /// itself when none is.
    func meant(by name: String, in current: String?) -> String {
        let candidates = matching(name)
        if let current, candidates.contains(current) { return current }
        return candidates.first ?? name
    }

    /// Where `database`'s columns are cached: its lower-cased name, unless another database has that too.
    func cacheName(of database: String) -> String {
        let key = database.lowercased()
        guard let several = spellings[key], several.count > 1, let position = several.firstIndex(of: database) else { return key }
        return key + String(Self.separator) + String(position)
    }

    var cacheNames: Set<String> { Set(all.map(cacheName)) }

    func database(ofCacheName cacheName: String) -> String {
        if let separator = cacheName.lastIndex(of: Self.separator), let position = Int(cacheName[cacheName.index(after: separator)...]),
           let several = spellings[String(cacheName[..<separator])], several.count > 1, several.indices.contains(position) {
            return several[position]
        }
        return matching(cacheName).first ?? cacheName
    }
}

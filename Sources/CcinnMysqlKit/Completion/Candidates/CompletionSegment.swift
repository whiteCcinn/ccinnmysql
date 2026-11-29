import Foundation

/// One candidate as the position offers it.
struct CompletionCandidate: Sendable {
    var item: CompletionItem
    /// The part of the label (UTF-16) the typed letters are matched with, the whole label when `nil`: a join is found by
    /// its table's name, not by the names in its condition. An empty part matches only while nothing is typed.
    var matchedPart: Range<Int>?

    init(_ item: CompletionItem, matchedPart: Range<Int>? = nil) {
        self.item = item
        self.matchedPart = matchedPart
    }
}

/// Candidates prepared for matching. Immutable, so a table list is prepared once per load and shared by every request.
final class CompletionSegment: Sendable {
    let items: [CompletionItem]
    let keys: CompletionKeys
    /// Equal matches keep this order while nothing is typed (the columns of a table); natural order otherwise.
    let keepsOrder: Bool
    /// `index(named:)` finds its items.
    let findsByName: Bool
    private let matchedParts: [Int: Range<Int>]
    private let indexByName: [String: Int]

    static let empty = CompletionSegment(named: [])

    /// Names of one kind of object, each once, in natural order (`t2` before `t10`), found by name.
    convenience init(named items: [CompletionItem]) {
        var keys = CompletionKeys()
        for item in items { keys.append(item.label) }
        let sortKeys = items.indices.map { Array(keys.bytes[keys.range(at: $0)]) }
        let order = items.indices.sorted { lhs, rhs in
            let comparison = CompletionRanking.naturalCompare(sortKeys[lhs], sortKeys[rhs])
            return comparison == 0 ? lhs < rhs : comparison < 0
        }
        let sorted = order.map { items[$0] }
        self.init(sorted, matchedParts: [:], keepsOrder: false, findsByName: true)
    }

    /// Candidates in their own order; the first of those with the same kind, label and detail.
    convenience init(_ candidates: [CompletionCandidate], keepsOrder: Bool = true) {
        var seen = Set<Identity>()
        seen.reserveCapacity(candidates.count)
        var items: [CompletionItem] = []
        items.reserveCapacity(candidates.count)
        var matchedParts: [Int: Range<Int>] = [:]
        for candidate in candidates {
            let item = candidate.item
            guard seen.insert(Identity(kind: item.kind, label: item.label, detail: item.detail)).inserted else { continue }
            if let part = candidate.matchedPart { matchedParts[items.count] = part }
            items.append(item)
        }
        self.init(items, matchedParts: matchedParts, keepsOrder: keepsOrder, findsByName: false)
    }

    /// Distinct items in their own order, found by name.
    convenience init(ordered items: [CompletionItem]) {
        self.init(items, matchedParts: [:], keepsOrder: true, findsByName: true)
    }

    private init(_ items: [CompletionItem], matchedParts: [Int: Range<Int>], keepsOrder: Bool, findsByName: Bool) {
        self.items = items
        self.matchedParts = matchedParts
        self.keepsOrder = keepsOrder
        self.findsByName = findsByName
        var keys = CompletionKeys()
        keys.reserve(labels: items.count, bytes: items.reduce(0) { $0 + $1.label.utf8.count })
        for (index, item) in items.enumerated() {
            if let part = matchedParts[index] {
                keys.append(Self.part(part, of: item.label))
            } else {
                keys.append(item.label)
            }
        }
        self.keys = keys
        indexByName = findsByName
            ? Dictionary(items.enumerated().map { ($1.label.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }) : [:]
    }

    /// Case-insensitive, O(1); `nil` in a segment that is not found by name.
    func index(named name: String) -> Int? { indexByName[name.lowercased()] }

    /// The same with a lower-cased name.
    func index(ofLowercased name: String) -> Int? { indexByName[name] }

    func contains(lowercased name: String) -> Bool { indexByName[name] != nil }

    /// One of its items is a name, and this one.
    func hasName(lowercased name: String) -> Bool {
        if findsByName { return indexByName[name].map { items[$0].kind.isName } ?? false }
        return items.contains { $0.kind.isName && $0.label.utf8.count == name.utf8.count && $0.label.lowercased() == name }
    }

    func hasName(beginningWith needle: CompletionNeedle) -> Bool {
        items.indices.contains { items[$0].kind.isName && keys.match($0, needle) >= .prefix }
    }

    /// The typed letters are matched with a part of the label only, so they can never be all of it.
    func matchesPart(at index: Int) -> Bool { !matchedParts.isEmpty && matchedParts[index] != nil }

    /// `items[index]` with the letters `needle` matched marked; `shift` UTF-16 units stand before the label.
    func marked(_ item: CompletionItem, at index: Int, _ needle: CompletionNeedle, shift: Int) -> CompletionItem {
        var item = item
        let part = matchedParts[index]
        let length = item.label.utf16.count
        let shift = min(shift, length)
        let matched = Self.part(part ?? shift..<length, of: item.label)
        let offset = part?.lowerBound ?? shift
        item.matchedRanges = CompletionMatcher.matchedRanges(in: matched, needle).map { ($0.lowerBound + offset)..<($0.upperBound + offset) }
        return item
    }

    private static func part(_ range: Range<Int>, of label: String) -> String {
        let units = Array(label.utf16)
        return String(decoding: units[range.clamped(to: 0..<units.count)], as: UTF16.self)
    }

    private struct Identity: Hashable {
        let kind: CompletionItem.Kind
        let label: String
        let detail: String?
    }
}

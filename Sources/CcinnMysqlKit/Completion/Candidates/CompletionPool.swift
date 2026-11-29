import Foundation
import os

/// A segment as one position offers it.
struct CompletionPart: Sendable {
    /// Writes a listed item as its position needs it, given the typed prefix.
    typealias Finish = @Sendable (CompletionItem, String) -> CompletionItem

    let segment: CompletionSegment
    /// Added to every item's own relevance.
    var relevance = 0
    /// Added to the relevance of single items, by their index.
    var boosts: [Int: Int] = [:]
    /// Offered only once so many characters are typed.
    var minimumPrefix = 0
    /// The best class its matches reach: names offered with a qualifier match behind the names that need none.
    var bestMatch = CompletionMatch.whole
    /// What its items are worth when typed in full, instead of their relevance: a word of the grammar is not replaced by
    /// a column of that name that nobody has mentioned.
    var relevanceInFull: Int?
    /// Offered only because everything was asked for: behind all that fits the position, however well it matches.
    var isExtra = false
    /// What stands before every label (`ads.`), which the typed letters are not matched with.
    var labelPrefix = ""
    /// Its qualifier, its letter case; `nil` where prepared items go in as they are.
    var finish: Finish?

    init(_ segment: CompletionSegment, relevance: Int = 0) {
        self.segment = segment
        self.relevance = relevance
    }
}

/// How often names were used, in buckets, looked up by the hash of a label. Immutable; kept for as long as requests come
/// with the same value.
final class CompletionUsageIndex: Sendable {
    static let none = CompletionUsageIndex(.none)

    private let buckets: [UInt64: Int]

    /// The index of the last request, and what it was made of.
    private static let last = OSAllocatedUnfairLock<(counts: [String: Int], index: CompletionUsageIndex)?>(initialState: nil)

    /// Made once per value: requests pass the same one until something is used.
    static func index(of usage: CompletionUsage) -> CompletionUsageIndex {
        guard !usage.counts.isEmpty else { return .none }
        // The same value shares its storage, so comparing it costs nothing.
        if let last = last.withLock({ $0 }), last.counts == usage.counts { return last.index }
        let index = CompletionUsageIndex(usage)
        last.withLock { $0 = (usage.counts, index) }
        return index
    }

    private init(_ usage: CompletionUsage) {
        var buckets: [UInt64: Int] = [:]
        buckets.reserveCapacity(usage.counts.count)
        var bytes: [UInt8] = []
        for (name, count) in usage.counts where count > 0 {
            bytes.removeAll(keepingCapacity: true)
            CompletionLetters.append(name, to: &bytes)
            buckets[CompletionLetters.hash(of: bytes[...])] = Self.bucket(count)
        }
        self.buckets = buckets
    }

    var isEmpty: Bool { buckets.isEmpty }

    func bucket(ofHash hash: UInt64) -> Int { buckets[hash] ?? 0 }

    /// 1 for one use, 2 for two or three, 3 for four to seven, …: a few uses more or less change nothing.
    private static func bucket(_ count: Int) -> Int { Int.bitWidth - max(count, 0).leadingZeroBitCount }
}

/// Every candidate for one cursor position: prepared segments shared with other requests and a small one of its own.
/// Immutable; shared between a result and the results narrowed from it.
final class CompletionPool: Sendable {
    let parts: [CompletionPart]
    let usage: CompletionUsageIndex

    static let empty = CompletionPool(parts: [], usage: .none)

    /// Keeps the first of items with the same kind, label and detail.
    convenience init(_ candidates: [CompletionItem], usage: CompletionUsage = .none) {
        let segment = CompletionSegment(candidates.map { CompletionCandidate($0) }, keepsOrder: false)
        self.init(parts: [CompletionPart(segment)], usage: usage)
    }

    /// What the names offered here say about a quoted text, in any letter case.
    func answers(_ question: CompletionNames.Question) -> Bool {
        switch question {
        case let .whole(name):
            let lowered = name.lowercased()
            return parts.contains { $0.labelPrefix.isEmpty && $0.segment.hasName(lowercased: lowered) }
        case let .beginning(typed):
            let needle = CompletionNeedle(typed)
            return parts.contains { $0.labelPrefix.isEmpty && $0.segment.hasName(beginningWith: needle) }
        }
    }

    init(parts: [CompletionPart], usage: CompletionUsage) {
        self.parts = parts.filter { !$0.segment.items.isEmpty }
        self.usage = CompletionUsageIndex.index(of: usage)
    }
}

import Foundation

/// A segment as one position offers it.
struct CompletionPart: Sendable {
    let segment: CompletionSegment
    /// Added to every item's own relevance.
    var relevance = 0
    /// Added to the relevance of single items, by their index.
    var boosts: [Int: Int] = [:]
    /// Offered only once so many characters are typed.
    var minimumPrefix = 0
    /// The best class its matches reach: names offered with a qualifier match behind the names that need none.
    var bestMatch = CompletionMatch.whole
    /// What stands before every label (`ads.`), which the typed letters are not matched with.
    var labelPrefix = ""
    /// Writes a listed item as this position needs it, given the typed prefix: its qualifier, its letter case.
    var finish: (@Sendable (CompletionItem, String) -> CompletionItem)?

    init(_ segment: CompletionSegment, relevance: Int = 0) {
        self.segment = segment
        self.relevance = relevance
    }
}

/// Every candidate for one cursor position: prepared segments shared with other requests and a small one of its own.
/// Immutable; shared between a result and the results narrowed from it.
final class CompletionPool: Sendable {
    let parts: [CompletionPart]
    /// Per part, how often each used item was used, in buckets; items never used are absent.
    let usage: [[Int: Int]]
    /// What a keyword's whole name is worth: as much as any keyword here, so it stays the first of them.
    let wholeKeywordRelevance: Int

    static let empty = CompletionPool(parts: [], usage: .none)

    /// Keeps the first of items with the same kind, label and detail.
    convenience init(_ candidates: [CompletionItem], usage: CompletionUsage = .none) {
        let segment = CompletionSegment(candidates.map { CompletionCandidate($0) }, keepsOrder: false)
        self.init(parts: [CompletionPart(segment)], usage: usage)
    }

    init(parts: [CompletionPart], usage: CompletionUsage) {
        let parts = parts.filter { !$0.segment.items.isEmpty }
        self.parts = parts
        self.usage = parts.map { Self.buckets(of: $0.segment, usage) }
        var best = 0
        for part in parts {
            // Only small segments hold keywords.
            guard part.segment.items.first?.kind == .keyword || part.segment.items.count <= Self.smallSegment else { continue }
            for item in part.segment.items where item.kind == .keyword { best = max(best, item.relevance + part.relevance) }
        }
        wholeKeywordRelevance = best
    }

    private static let smallSegment = 2_000

    private static func buckets(of segment: CompletionSegment, _ usage: CompletionUsage) -> [Int: Int] {
        guard !usage.counts.isEmpty else { return [:] }
        var buckets: [Int: Int] = [:]
        if segment.items.count > usage.counts.count, segment.findsByName {
            for (name, count) in usage.counts {
                if let index = segment.index(ofLowercased: name), count > 0 { buckets[index] = bucket(count) }
            }
        } else {
            for (index, item) in segment.items.enumerated() {
                let count = usage.weight(of: item.label)
                if count > 0 { buckets[index] = bucket(count) }
            }
        }
        return buckets
    }

    /// 1 for one use, 2 for two or three, 3 for four to seven, …: a few uses more or less change nothing.
    private static func bucket(_ count: Int) -> Int { Int.bitWidth - max(count, 0).leadingZeroBitCount }
}

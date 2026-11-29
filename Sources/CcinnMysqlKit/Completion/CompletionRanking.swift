import Foundation
import MySQLKit

/// Ordering of completion candidates against the typed prefix.
enum CompletionRanking {
    /// The `limit` best candidates for `prefix`, their matched letters marked: what fits the position before what was only
    /// asked for, then by match class (whatever was typed in full first, of any kind), relevance, usage, kind,
    /// then (once something is typed) shorter labels and natural order (`t2` before `t10`). While nothing is typed a
    /// segment that keeps its order (a table's columns) does, whatever was used lately. O(candidates); a back-quoted
    /// name takes only names. `separated`: a word follows at once, so what goes in needs a space after it.
    static func rank(_ pool: CompletionPool, prefix: String, limit: Int, quoted: Bool = false, separated: Bool = false) -> [CompletionItem] {
        let needle = CompletionNeedle(prefix)
        let length = prefix.utf16.count
        var best = TopK.Selection<Ranked>(count: limit) { precedes($0, $1, in: pool) }
        for (partIndex, part) in pool.parts.enumerated() where part.minimumPrefix <= length {
            rank(part, index: partIndex, needle, pool, quoted: quoted, into: &best)
        }
        return best.sorted().map { (ranked: Ranked) -> CompletionItem in
            let item = finished(ranked, in: pool, prefix: prefix, needle)
            return separated && item.caretOffset == nil && !item.insertText.hasSuffix(".") ? item.with(trailingSpace: true) : item
        }
    }

    private static func rank(_ part: CompletionPart, index partIndex: Int, _ needle: CompletionNeedle, _ pool: CompletionPool,
                             quoted: Bool, into best: inout TopK.Selection<Ranked>) {
        let segment = part.segment
        let showsUsage = !pool.usage.isEmpty && !(needle.isEmpty && segment.keepsOrder)
        for index in segment.items.indices {
            var match = segment.keys.match(index, needle)
            guard match != .none else { continue }
            let kind = segment.items[index].kind
            if quoted, !kind.isName { continue }
            var relevance = segment.items[index].relevance + part.relevance
            if !part.boosts.isEmpty { relevance += part.boosts[index] ?? 0 }
            if kind == .keyword, !needle.isEmpty, match < .laterWord { continue }
            if match == .whole, segment.matchesPart(at: index) { match = .prefix }
            if match == .whole, let inFull = part.relevanceInFull { relevance = inFull }
            let order = Ranked.order(isExtra: part.isExtra, match: min(match, part.bestMatch), relevance: relevance,
                                     usage: showsUsage ? pool.usage.bucket(ofHash: segment.keys.hash(at: index)) : 0, kind: kind,
                                     length: needle.isEmpty ? 0 : segment.keys.range(at: index).count)
            best.insert(Ranked(order: order, part: partIndex, index: index))
        }
    }

    /// Where a candidate stands: `order` first, then the labels.
    private struct Ranked {
        /// Whether it fits, match class, relevance, usage, kind and length in one number, the best highest.
        let order: UInt64
        let part: Int
        let index: Int

        static func order(isExtra: Bool, match: CompletionMatch, relevance: Int, usage: Int, kind: CompletionItem.Kind, length: Int) -> UInt64 {
            let fitBits: UInt64 = isExtra ? 0 : 1 << 62
            let matchBits = UInt64(match.rawValue) << 56
            let relevanceBits = UInt64(max(0, min(relevance, 0xFFFF))) << 40
            let usageBits = UInt64(max(0, min(usage, 0x3F))) << 32
            let kindBits = UInt64(0xF - min(max(kind.rawValue, 0), 0xF)) << 24
            let lengthBits = UInt64(0xFFFFFF - min(length, 0xFFFFFF))
            return fitBits | matchBits | relevanceBits | usageBits | kindBits | lengthBits
        }
    }

    private static func precedes(_ lhs: Ranked, _ rhs: Ranked, in pool: CompletionPool) -> Bool {
        if lhs.order != rhs.order { return lhs.order > rhs.order }
        let left = pool.parts[lhs.part].segment
        let right = pool.parts[rhs.part].segment
        // Lengths are compared only once something is typed, and nothing keeps its own order then.
        let isTyped = lhs.order & 0xFFFFFF != 0xFFFFFF
        let leftKeeps = !isTyped && left.keepsOrder
        let rightKeeps = !isTyped && right.keepsOrder
        if leftKeeps != rightKeeps { return leftKeeps }
        if !leftKeeps {
            // A segment of names is in natural order.
            if lhs.part == rhs.part, left.findsByName, !left.keepsOrder { return lhs.index < rhs.index }
            let order = naturalCompare(left.keys.bytes[left.keys.range(at: lhs.index)], right.keys.bytes[right.keys.range(at: rhs.index)])
            if order != 0 { return order < 0 }
        }
        return lhs.part == rhs.part ? lhs.index < rhs.index : lhs.part < rhs.part
    }

    private static func finished(_ ranked: Ranked, in pool: CompletionPool, prefix: String, _ needle: CompletionNeedle) -> CompletionItem {
        let part = pool.parts[ranked.part]
        var item = part.segment.items[ranked.index]
        if let finish = part.finish { item = finish(item, prefix) }
        guard !needle.isEmpty else { return item }
        return part.segment.marked(item, at: ranked.index, needle, shift: part.labelPrefix.utf16.count)
    }

    /// Names go back-quoted into a back-quoted name.
    static func backQuoted(_ item: CompletionItem) -> CompletionItem {
        guard item.kind.isName else { return item }
        var quoted = CompletionItem(kind: item.kind, label: item.label, insertText: SQLText.quoteIdentifier(item.label), detail: item.detail,
                                    documentation: item.documentation, relevance: item.relevance)
        quoted.matchedRanges = item.matchedRanges
        return quoted
    }

    /// -1, 0 or 1; 0 only for equal names. Runs of digits compare by value (`t2` < `t10`), then, when nothing else differs,
    /// those with fewer leading zeros come first (`t1` < `t01`); everything else by UTF-8 unit.
    static func naturalCompare(_ lhs: ArraySlice<UInt8>, _ rhs: ArraySlice<UInt8>) -> Int {
        var left = lhs.startIndex
        var right = rhs.startIndex
        while left < lhs.endIndex, right < rhs.endIndex {
            if isDigit(lhs[left]), isDigit(rhs[right]) {
                let leftRun = digitRun(lhs, from: left)
                let rightRun = digitRun(rhs, from: right)
                let leftLength = leftRun.end - leftRun.significant
                let rightLength = rightRun.end - rightRun.significant
                if leftLength != rightLength { return leftLength < rightLength ? -1 : 1 }
                for offset in 0..<leftLength where lhs[leftRun.significant + offset] != rhs[rightRun.significant + offset] {
                    return lhs[leftRun.significant + offset] < rhs[rightRun.significant + offset] ? -1 : 1
                }
                left = leftRun.end
                right = rightRun.end
                continue
            }
            if lhs[left] != rhs[right] { return lhs[left] < rhs[right] ? -1 : 1 }
            left += 1
            right += 1
        }
        let leftRest = lhs.endIndex - left
        let rightRest = rhs.endIndex - right
        if leftRest != rightRest { return leftRest < rightRest ? -1 : 1 }
        if lhs.count != rhs.count { return lhs.count < rhs.count ? -1 : 1 }
        // As many zeros in all, in other places.
        guard let place = lhs.indices.first(where: { lhs[$0] != rhs[rhs.startIndex + ($0 - lhs.startIndex)] }) else { return 0 }
        return lhs[place] > rhs[rhs.startIndex + (place - lhs.startIndex)] ? -1 : 1
    }

    /// The digits starting at `start`: where they end, and where they start once leading zeros (but the last) are skipped.
    private static func digitRun(_ units: ArraySlice<UInt8>, from start: Int) -> (significant: Int, end: Int) {
        var end = start
        while end < units.endIndex, isDigit(units[end]) { end += 1 }
        var significant = start
        while significant < end - 1, units[significant] == 0x30 { significant += 1 }
        return (significant, end)
    }

    static func naturalCompare(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int { naturalCompare(lhs[...], rhs[...]) }

    private static func isDigit(_ unit: UInt8) -> Bool { CompletionLetters.isDigit(unit) }
}

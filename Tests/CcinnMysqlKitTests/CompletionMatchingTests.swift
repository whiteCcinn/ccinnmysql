import Foundation
import Testing
@testable import CcinnMysqlKit

/// How typed letters match labels, which letters that highlights, and the order of equal matches (design D3).
@Suite("Completion matching")
struct CompletionMatchingTests {
    private static func match(_ label: String, _ typed: String) -> CompletionMatch {
        CompletionMatcher.match(label, CompletionNeedle(typed))
    }

    /// The label with its matched letters in brackets.
    private static func marked(_ label: String, _ typed: String) -> String {
        let units = Array(label.utf16)
        var result: [UInt16] = []
        var position = 0
        for range in CompletionMatcher.matchedRanges(in: label, CompletionNeedle(typed)) {
            result += units[position..<range.lowerBound]
            result += Array("[".utf16) + units[range] + Array("]".utf16)
            position = range.upperBound
        }
        result += units[position...]
        return String(decoding: result, as: UTF16.self)
    }

    // MARK: Classes

    @Test func matchClassesBestFirst() {
        #expect(Self.match("orders", "orders") == .whole)
        #expect(Self.match("orders", "ORD") == .prefix)
        #expect(Self.match("order_items", "oit") == .words)
        #expect(Self.match("customer_id", "custid") == .words)
        #expect(Self.match("customer_order_id", "cid") == .words, "a word in between may be skipped")
        #expect(Self.match("GROUP_CONCAT", "gc") == .words)
        #expect(Self.match("GROUP BY", "gb") == .words)
        #expect(Self.match("dw_crm_hour", "crm") == .laterWord)
        #expect(Self.match("dw_crm_hour", "crm_h") == .laterWord)
        #expect(Self.match("payment_record", "ecord") == .substring)
        #expect(Self.match("payment_record", "ec") == .none, "two letters in the middle of a word are no match")
        #expect(Self.match("order_items", "odrtm") == .letters)
        #expect(Self.match("shop_order_items", "oit") == .letters, "words in order from a later word")
        #expect(Self.match("status_log", "us") == .none)
        #expect(Self.match("orders", "od") == .none, "two scattered letters are no match")
        #expect(Self.match("orders", "ordersx") == .none)
        #expect(Self.match("orders", "") == .letters, "nothing typed matches everything equally")
        let ordered: [CompletionMatch] = [.none, .letters, .substring, .laterWord, .words, .prefix, .whole]
        #expect(ordered == ordered.sorted())
    }

    @Test func camelHumpsAreWords() {
        #expect(Self.match("orderItemId", "oii") == .words)
        #expect(Self.match("orderItemId", "item") == .laterWord)
        #expect(Self.match("HTTPServerLog", "hsl") == .words)
        #expect(Self.match("ST_AsText", "sat") == .words)
        #expect(Self.match("t10_report", "t10r") == .words)
    }

    @Test func wordPrefixesNeedNotBeTheLongest() {
        #expect(Self.match("aa_ab", "aab") == .words)
        #expect(Self.match("order_items", "ord_it") == .words, "typed separators count")
        #expect(Self.match("order_items", "ord_") == .words)
    }

    @Test func aTypedSeparatorMatchesTheSeparatorOnly() {
        #expect(Self.match("a_b_c", "a_c") == .words)
        #expect(Self.match("a.b", "a_b") == .none)
    }

    @Test func nonASCIIAndOddLabels() {
        #expect(Self.match("吉隆坡", "吉") == .prefix)
        #expect(Self.match("Größe_total", "grö") == .prefix)
        #expect(Self.match("Größe_total", "groß") == .none)
        #expect(Self.match("Größe_total", "gtot") == .words)
        #expect(Self.match("İstanbul", "x") == .none)
        #expect(Self.match("", "a") == .none)
        #expect(Self.match("_hidden", "hid") == .laterWord)
        #expect(Self.match("a", String(repeating: "a", count: 200)) == .none)
        let long = String(repeating: "a_", count: 200)
        #expect(Self.match(long, String(repeating: "a", count: 100)) == .letters, "more letters than word matching follows")
    }

    // MARK: Highlights

    @Test func matchedLettersAreMarked() {
        #expect(Self.marked("orders", "ord") == "[ord]ers")
        #expect(Self.marked("orders", "orders") == "[orders]")
        #expect(Self.marked("order_items", "oit") == "[o]rder_[it]ems")
        #expect(Self.marked("customer_id", "custid") == "[cust]omer_[id]")
        #expect(Self.marked("order_items", "ord_it") == "[ord]er[_it]ems")
        #expect(Self.marked("aa_ab", "aab") == "[a]a_[ab]")
        #expect(Self.marked("dw_crm_hour", "crm") == "dw_[crm]_hour")
        #expect(Self.marked("payment_record", "ecord") == "payment_r[ecord]")
        #expect(Self.marked("order_items", "odrtm") == "[o]r[d]e[r]_i[t]e[m]s")
        #expect(Self.marked("orders", "") == "orders")
        #expect(Self.marked("orders", "xyz") == "orders")
        #expect(Self.marked("Größe_total", "grtot") == "Größe_total".replacingOccurrences(of: "Gr", with: "[Gr]").replacingOccurrences(of: "tot", with: "[tot]"))
        #expect(Self.marked("表_Größe", "gr") == "表_[Gr]öße", "UTF-16 offsets of the label, not bytes")
        #expect(Self.marked("😀_order", "ord") == "😀_[ord]er")
    }

    @Test func everyMatchIsMarkedWithExactlyTheTypedLetters() {
        var generator = SystemRandomNumberGenerator()
        let letters = Array("abAB_ 1é")
        func word(_ count: ClosedRange<Int>) -> String {
            String((0..<Int.random(in: count, using: &generator)).map { _ in letters.randomElement(using: &generator) ?? "a" })
        }
        for _ in 0..<4_000 {
            let label = word(0...12)
            let typed = word(1...5)
            let ranges = CompletionMatcher.matchedRanges(in: label, CompletionNeedle(typed))
            let isMatch = Self.match(label, typed) != .none
            #expect(isMatch == !ranges.isEmpty, "\(label) \(typed)")
            guard isMatch else { continue }
            let units = Array(label.utf16)
            #expect(ranges.allSatisfy { $0.lowerBound >= 0 && $0.upperBound <= units.count && !$0.isEmpty })
            #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound < $1.lowerBound }, "ascending and merged")
            let matched = String(decoding: ranges.flatMap { units[$0] }, as: UTF16.self)
            #expect(matched.lowercased() == typed.lowercased(), "\(label) \(typed) \(ranges)")
        }
    }

    // MARK: Order

    private static func item(_ kind: CompletionItem.Kind, _ label: String, relevance: Int = 0, detail: String? = nil) -> CompletionItem {
        CompletionItem(kind: kind, label: label, insertText: label, detail: detail, relevance: relevance)
    }

    private static func ranked(_ items: [CompletionItem], _ typed: String, usage: CompletionUsage = .none) -> [String] {
        CompletionRanking.rank(CompletionPool(items, usage: usage), prefix: typed, limit: 100).map(\.label)
    }

    @Test func theMatchClassDecidesFirst() {
        let items = [Self.item(.column, "total_cost", relevance: 900), Self.item(.column, "cost"), Self.item(.column, "cost_center")]
        #expect(Self.ranked(items, "cost") == ["cost", "cost_center", "total_cost"])
    }

    @Test func relevanceThenUsageThenKindThenLength() {
        #expect(Self.ranked([Self.item(.column, "city"), Self.item(.column, "city_code", relevance: 5)], "ci") == ["city_code", "city"])
        let usage = CompletionUsage(counts: ["city_code": 9])
        #expect(Self.ranked([Self.item(.column, "city"), Self.item(.column, "city_code")], "ci", usage: usage) == ["city_code", "city"])
        #expect(Self.ranked([Self.item(.function, "ab"), Self.item(.column, "abc")], "a") == ["abc", "ab"])
        #expect(Self.ranked([Self.item(.column, "abcd"), Self.item(.column, "abc")], "a") == ["abc", "abcd"])
        #expect(Self.ranked([Self.item(.table, "t10"), Self.item(.table, "t02"), Self.item(.table, "t1x")], "t") == ["t1x", "t02", "t10"])
    }

    @Test func usageCountsInLogarithmicBuckets() {
        let close = CompletionUsage(counts: ["bbb": 5, "aaa": 4])
        #expect(Self.ranked([Self.item(.table, "bbb"), Self.item(.table, "aaa")], "", usage: close) == ["aaa", "bbb"], "one bucket: natural order")
        let far = CompletionUsage(counts: ["bbb": 400, "aaa": 2])
        #expect(Self.ranked([Self.item(.table, "bbb"), Self.item(.table, "aaa")], "", usage: far) == ["bbb", "aaa"])
        #expect(Self.ranked([Self.item(.table, "a")], "", usage: CompletionUsage(counts: ["a": -4])) == ["a"])
    }

    // Lead's decision: Return must not replace what was typed in full with a longer name.
    @Test func whatIsTypedInFullComesFirstWhateverItIs() {
        let items = [Self.item(.keyword, "NULL", relevance: 10), Self.item(.keyword, "NULLS LAST", relevance: 90),
                     Self.item(.column, "nullable", relevance: 500)]
        #expect(Self.ranked(items, "nul") == ["nullable", "NULLS LAST", "NULL"], "not typed in full: relevance decides")
        #expect(Self.ranked(items, "null") == ["NULL", "nullable", "NULLS LAST"])
        #expect(Self.ranked(items, "NuLl").first == "NULL", "in any letter case")
        let tied = [Self.item(.keyword, "SELECT"), Self.item(.table, "SELECTED")]
        #expect(Self.ranked(tied, "select") == ["SELECT", "SELECTED"], "a kind listed before keywords does not change that")
        let same = [Self.item(.keyword, "DATE", relevance: 100), Self.item(.function, "DATE", relevance: 220), Self.item(.column, "date", relevance: 500)]
        #expect(Self.ranked(same, "date") == ["date", "DATE", "DATE"], "among those typed in full, relevance decides")
    }

    @Test func aPartOfALabelIsNotTypedInFull() {
        let join = CompletionCandidate(Self.item(.snippet, "customers c ON c.id = o.id", relevance: 900), matchedPart: 0..<9)
        let segment = CompletionSegment([join, CompletionCandidate(Self.item(.table, "customers", relevance: 100))])
        let pool = CompletionPool(parts: [CompletionPart(segment)], usage: .none)
        #expect(CompletionRanking.rank(pool, prefix: "customer", limit: 5).map(\.kind) == [.snippet, .table])
        #expect(CompletionRanking.rank(pool, prefix: "customers", limit: 5).map(\.kind) == [.table, .snippet])
    }

    @Test func whatIsOfferedOnlyBecauseEverythingWasAskedForComesLast() {
        var extra = CompletionPart(CompletionSegment([CompletionCandidate(Self.item(.keyword, "STATUS", relevance: 900))]))
        extra.isExtra = true
        let fitting = CompletionPart(CompletionSegment([CompletionCandidate(Self.item(.column, "has_status")), CompletionCandidate(Self.item(.column, "x_status_y"))]))
        let pool = CompletionPool(parts: [extra, fitting], usage: .none)
        #expect(CompletionRanking.rank(pool, prefix: "status", limit: 5).map(\.label) == ["has_status", "x_status_y", "STATUS"])
        #expect(CompletionRanking.rank(pool, prefix: "", limit: 5).last?.label == "STATUS")
        #expect(CompletionRanking.rank(CompletionPool(parts: [extra], usage: .none), prefix: "status", limit: 5).map(\.label) == ["STATUS"])
    }

    @Test func keywordsMatchByTheirWordsOnly() {
        let items = [Self.item(.keyword, "ORDER BY"), Self.item(.column, "ordered_by_name")]
        #expect(Self.ranked(items, "rder") == ["ordered_by_name"])
        #expect(Self.ranked(items, "odb") == ["ordered_by_name"])
        #expect(Self.ranked([Self.item(.keyword, "IS NOT NULL")], "null") == ["IS NOT NULL"])
    }

    @Test func rankedItemsCarryTheirMatchedLetters() {
        let items = CompletionRanking.rank(CompletionPool([Self.item(.column, "customer_id")]), prefix: "custid", limit: 10)
        #expect(items.map(\.matchedRanges) == [[0..<4, 9..<11]])
    }

    @Test func equalItemsAreListedOnce() {
        let items = [Self.item(.column, "id", detail: "orders"), Self.item(.column, "id", detail: "orders"), Self.item(.column, "id", detail: "customers")]
        #expect(CompletionRanking.rank(CompletionPool(items), prefix: "", limit: 10).count == 2)
    }

    @Test func naturalOrderComparesNumbersByValue() {
        func compare(_ lhs: String, _ rhs: String) -> Int { CompletionRanking.naturalCompare(Array(lhs.utf8), Array(rhs.utf8)) }
        #expect(compare("t2", "t10") < 0)
        #expect(compare("t010", "t9") > 0)
        #expect(compare("a", "a") == 0)
        #expect(compare("a", "ab") < 0)
        #expect(compare("99999999999999999999999", "100000000000000000000000") < 0, "longer than any integer")
    }

    @Test func matchingLongLabelsStaysLinear() async {
        let needle = CompletionNeedle(String(repeating: "a", count: 40) + "bb")
        let growth = await measureGrowth(size: 200, make: { String(repeating: "ab_", count: $0) }, run: { label in
            CompletionMatcher.match(label, needle).rawValue
        })
        #expect(growth.isLinear, "\(growth)")
    }
}

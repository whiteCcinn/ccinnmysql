import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// Smaller findings of the engine review (7).
@Suite("Completion details")
struct CompletionDetailsTests {
    private static func complete(_ text: String, schema: SchemaSnapshot = CompletionFixture.schema, options: CompletionOptions = CompletionOptions(),
                                 invocation: Int = 0) -> CompletionResult {
        CompletionCandidatesTests.complete(text, schema: schema, options: options, invocation: invocation)
    }

    private static func labels(_ text: String, schema: SchemaSnapshot) -> [String] { complete(text, schema: schema).items.map(\.label) }

    private static func item(_ text: String, _ label: String, options: CompletionOptions) -> CompletionItem? {
        complete(text, options: options).items.first { $0.label == label }
    }

    private static func snippets(_ text: String) -> [String] { CompletionCandidatesTests.snippets(text) }

    @Test func longLabelsAreMatchedByTheirStart() {
        let long = String(repeating: "ab", count: 4_000)
        #expect(CompletionMatcher.match(long, CompletionNeedle("aba")) == .prefix)
        #expect(CompletionMatcher.match(long + "_zz", CompletionNeedle("zz")) == .none)
        #expect(CompletionMatcher.match(long, CompletionNeedle(String(repeating: "ab", count: 100))) == .prefix)
        #expect(CompletionMatcher.match(long, CompletionNeedle(String(long.prefix(CompletionKeys.maxLabelBytes)))) == .prefix, "not all of it")
        #expect(CompletionMatcher.matchedRanges(in: long, CompletionNeedle("bab")) == [1..<4])
        let name = String(repeating: "é", count: 128)
        #expect(CompletionMatcher.match(name, CompletionNeedle(name)) == .whole, "as long as any name")
    }

    @Test func usageIsPreparedOncePerValue() {
        // The last value is kept process-wide, and other tests use theirs meanwhile: one of a few tries meets its own.
        let usage = CompletionUsage(counts: ["city": 3, "a name of this test": 1])
        let isKept = (0..<200).contains { _ in CompletionUsageIndex.index(of: usage) === CompletionUsageIndex.index(of: usage) }
        #expect(isKept)
        let other = CompletionUsageIndex.index(of: CompletionUsage(counts: ["city": 3, "b": 1]))
        #expect(other !== CompletionUsageIndex.index(of: usage))
        #expect(CompletionUsageIndex.index(of: .none).isEmpty)
    }
}

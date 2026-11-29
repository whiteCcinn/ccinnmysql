import Testing
@testable import CcinnMysqlKit

@Suite("Completion at the start of a statement")
struct CompletionStatementStartTests {
    private func labels(_ text: String) -> [String] {
        CompletionEngine.complete(CompletionRequest(text: text, cursor: text.utf16.count), schema: SchemaSnapshot()).items.map(\.label)
    }

    /// Accepting `describe` for a `desc` typed in full would replace what was typed.
    @Test func descIsOfferedAsItIsTyped() {
        #expect(labels("desc").first == "desc")
        #expect(labels("DESC").first == "DESC")
        #expect(Set(labels("des").prefix(2)) == ["desc", "describe"])
    }
}

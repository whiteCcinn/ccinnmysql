import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

/// Names go in so that they are read back as names (engine review 6).
@Suite("Completion quoting")
struct CompletionQuotingTests {
    /// A name that the reader would take for something else is quoted, so it is read as what was meant.
    @Test func everyWordIsReadBackAsTheNameItIs() {
        let words = SQLKeywords.all.union(SQLKeywords.reserved).union(CompletionKeywords.endsName).union(["OFFSET", "RETURNING"])
        for word in words.sorted() where word.allSatisfy({ $0.isLetter || $0 == "_" }) {
            let name = CompletionEngine.quoteIfNeeded(word.lowercased())
            func outline(_ text: String) -> SQLOutline { SQLOutline.parse(tokens: SQLLexer(text).tokens(), lexer: SQLLexer(text)) }
            let selected = outline("SELECT \(name), id FROM orders o WHERE 1")
            #expect(selected.blocks[0].outputs.map(\.name) == [word.lowercased(), "id"], "\(name) in a SELECT list")
            #expect(selected.blocks[0].sources.map(\.alias) == ["o"], "\(name) before FROM")
            let read = outline("SELECT 1 FROM \(name) x JOIN \(name) ON 1")
            #expect(read.blocks[0].sources.map(\.kind) == [.table(path: [word.lowercased()]), .table(path: [word.lowercased()])], "FROM \(name)")
        }
        for word in ["returning", "offset", "Offset", "RETURNING"] { #expect(CompletionEngine.quoteIfNeeded(word) == "`\(word)`") }
        #expect(CompletionEngine.quoteIfNeeded("status") == "status")
    }
}

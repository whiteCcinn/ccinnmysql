import AppKit
@testable import CcinnMysqlKit
import MySQLKit
import Testing
@testable import CcinnMysql

/// Return on a keyword typed in full, in an editor that completes with the engine (spec "A word typed in full").
@Suite("Keyword typed in full", .serialized)
@MainActor
struct KeywordTypedInFullTests {
    private static let schema: SchemaSnapshot = {
        let columns = ["x", "nullable", "selected"].map {
            ColumnInfo(name: $0, ordinal: 1, dataType: "int", columnType: "int", isNullable: true)
        }
        return SchemaSnapshot(currentDatabase: "demo", databases: ["demo"],
                              objectsByDatabase: ["demo": [SchemaSnapshot.ObjectEntry(name: "t", kind: .table)]],
                              columnsByTable: [TableKey(database: "demo", table: "t"): columns])
    }()

    private func editor(_ text: String, options: CompletionOptions = CompletionOptions()) -> EditorHarness {
        let harness = EditorHarness(text, completionProvider: { request, deliver in
            deliver(CompletionEngine.complete(request, schema: Self.schema, options: options))
            return nil
        })
        harness.placeCaretAtEnd()
        return harness
    }

    private func pressReturn(_ harness: EditorHarness) { harness.press(#selector(NSResponder.insertNewline(_:))) }

    @Test func returnBreaksTheLineAndLeavesTheWordAsTyped() {
        let harness = editor("UPDATE t SET x = ")
        harness.typeAtCaret("null")
        #expect(harness.listedLabels?.prefix(2) == ["null", "nullable"], "the list is open, or this proves nothing")
        #expect(harness.selectedLabel == "null")
        pressReturn(harness)
        #expect(harness.textView.string == "UPDATE t SET x = null\n")
        #expect(harness.caret == 22, "after the line break")
        #expect(harness.panel == nil)
    }

    @Test func returnStillAddsTheSpaceAKeywordNeeds() {
        let harness = editor("SELECT * FROM t WHERE x IN (")
        harness.typeAtCaret("select")
        #expect(harness.listedLabels?.prefix(2) == ["select", "selected"])
        pressReturn(harness)
        #expect(harness.textView.string == "SELECT * FROM t WHERE x IN (select ")
        #expect(harness.caret == 35)
    }

    @Test func aChosenLetterCaseIsApplied() {
        let harness = editor("update t set x = ", options: CompletionOptions(keywordCase: .upper))
        harness.typeAtCaret("null")
        #expect(harness.listedLabels?.prefix(2) == ["NULL", "nullable"])
        pressReturn(harness)
        #expect(harness.textView.string == "update t set x = NULL")
        pressReturn(harness)
        #expect(harness.textView.string == "update t set x = NULL\n", "the second Return breaks the line")
    }
}

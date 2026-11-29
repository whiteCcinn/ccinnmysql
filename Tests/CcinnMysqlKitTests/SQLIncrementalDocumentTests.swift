import Foundation
import Testing
@testable import CcinnMysqlKit

/// The incremental document is at any time what the lexer and the splitter find in the whole text.
@Suite("SQL incremental document", .serialized)
struct SQLIncrementalDocumentTests {
    static let modes: [SQLLexingMode] = [
        .standard, SQLLexingMode(backslashEscapes: false), SQLLexingMode(ansiQuotes: true), SQLLexingMode(backslashEscapes: false, ansiQuotes: true),
    ]

    // MARK: Cases

    /// Edits whose effect reaches beyond what they touch.
    @Test func editsThatChangeTheirSurroundings() {
        Self.check("SELECT 'a', 'b', 'c'; SELECT 2", [(8, 1, ""), (8, 0, "'"), (12, 1, "\""), (0, 0, "'"), (0, 1, "")])
        Self.check("a /* b */ c; d /* e */ f", [(2, 1, ""), (2, 0, "/"), (7, 2, ""), (7, 0, "*/"), (3, 0, "!"), (3, 0, "M"), (24, 0, " /*")])
        Self.check("a -- b; c\n d; e", [(4, 1, ""), (4, 0, " "), (3, 1, ""), (3, 0, "-"), (9, 1, ""), (2, 0, "'")])
        Self.check("a --", [(4, 0, "x"), (4, 1, ""), (4, 0, "\n"), (3, 0, " ")])
        Self.check("1e+5 1e+x .5 t.5 `t`.5 t.5e+3", [(3, 1, "x"), (3, 1, "5"), (2, 1, ""), (13, 1, ")"), (13, 1, "t"), (19, 1, ""), (23, 0, "1")])
        Self.check("x'4142' b'01' x'41zz' x'414'", [(6, 0, "z"), (6, 1, ""), (18, 1, ""), (18, 1, "4"), (27, 0, "1"), (0, 1, "y"), (14, 0, "."), (14, 0, "t")])
        Self.check("x'41" + String(repeating: "42", count: 40) + "g'; SELECT 1", [(84, 1, ""), (84, 0, "g"), (0, 0, " "), (84, 2, "1"), (84, 1, "'")])
        // A dot is where readings look alike and go on differently: `t.x'41'` is a name and a string, `).x'41'` a literal.
        Self.check("t.x'41' b", [(0, 1, ")"), (0, 1, "t"), (0, 0, "`"), (1, 0, "`")])
        Self.check("a.b.c.1e5 .5 a .5", [(2, 1, ""), (1, 1, ""), (1, 0, "."), (10, 0, "x"), (15, 1, "")])
        Self.check("a<=>b a->>b a!=b", [(3, 0, " "), (2, 1, ""), (8, 0, "="), (9, 0, "|")])
        Self.check("@a @@b @`c d` @", [(1, 0, "@"), (7, 1, ""), (8, 0, "`"), (15, 0, "x")])
        Self.check("SELECT 1;\r\nSELECT '\u{1F600}';\r\n名 = 2", [(19, 2, "ab"), (19, 1, "c"), (9, 1, ""), (9, 0, "\r"), (21, 0, "é")])
        Self.check("\\N \\Nx 'a\\'b' 'c'", [(0, 1, ""), (0, 0, "\\"), (9, 1, ""), (9, 0, "\\")])
    }

    @Test func delimiterLines() {
        let script = "SELECT 1;\nDELIMITER //\nCREATE PROCEDURE p() BEGIN SELECT 1; SELECT 2; END//\nDELIMITER ;\nSELECT 3; SELECT 4"
        Self.check(script, [(10, 1, "x"), (10, 1, "D"), (20, 2, "$$"), (20, 2, "//"), (19, 1, ""), (19, 0, " "), (0, 0, "'"), (0, 1, ""),
                            (22, 0, " "), (22, 0, "x"), (9, 1, ""), (9, 0, "\n"), (8, 1, ""), (8, 0, ";")])
        Self.check("DELIMITE ;; a; b;; c", [(8, 0, "R"), (8, 1, ""), (0, 0, " "), (0, 0, "a\n"), (0, 2, "")])
        Self.check("-- note\n  DELIMITER $$\n a; b$$ c", [(0, 2, ""), (0, 0, "--"), (8, 0, "/* x */"), (8, 7, ""), (8, 0, "y ")])
        // The delimiter is a letter of DELIMITER, so the place where a statement ends lies before what makes the word one.
        Self.check("DELIMITER D\nDELIMITERx b", [(21, 1, " "), (21, 1, "x"), (20, 1, "x"), (20, 1, "R")])
        Self.check("DELIMITER E\nDELIMITERx b", [(21, 1, " "), (21, 1, "x"), (20, 1, "x"), (20, 1, "R")])
        Self.check("delimiter ;\n;;delimiter x\nx a x b", [(12, 1, ""), (12, 2, "\n"), (0, 1, "")])
    }

    /// A statement long enough to be read from its middle, with blanks and comments around.
    @Test func longStatements() {
        let values = String(repeating: "(1, 'x;y', \"z\"), -- ;\n", count: 400)
        let script = "SELECT 1;\n  /* note; */ INSERT INTO t VALUES " + values + "(2)" + String(repeating: " ", count: 3_000) + "; SELECT 2"
        let length = script.utf16.count
        Self.check(script, [(20, 0, "x"), (5_000, 0, "x"), (5_000, 1, ";"), (5_000, 1, "x"), (12, 0, "SELECT 0; "), (12, 10, ""),
                            (length - 1_500, 0, "y"), (length - 1_500, 1, ""), (length - 3_000, 0, "y"), (length - 2_000, 900, ""), (30, 0, "'"), (30, 1, "")])
        Self.check(String(repeating: "-- D\n", count: 1_000) + "DELIMITER //\na; b//", [(100, 0, "D"), (2_000, 5, ""), (2_500, 0, "\nx\n"), (4_990, 0, "x")])
    }

    @Test func rangesOutsideTheTextAreRefused() {
        var document = SQLIncrementalDocument("SELECT 1")
        let before = document.tokens
        for range in [0..<9, Int.max..<Int.max, -1..<2] {
            let applied = document.replace(range, with: [])
            #expect(!applied, "\(range)")
        }
        #expect(document.tokens == before)
        #expect(document.length == 8)
    }

    /// What is known ends with a name that the text behind it, not read yet, can make part of a literal.
    @Test func anEditBehindWhatIsRead() {
        var document = SQLIncrementalDocument(units: Array("x'41zz' y".utf16), reading: 0)
        #expect(document.readLength == 1)
        document.replace(4..<6, with: Array("42".utf16), reading: 0)
        #expect(Self.problems(with: document, "made a literal").isEmpty)
        document.replace(5..<6, with: Array("g".utf16), reading: 0)
        #expect(Self.problems(with: document, "made a string").isEmpty)
    }

    @Test func anEmptyDocument() {
        Self.check("", [(0, 0, "SELECT 1; SELECT 2"), (0, 18, ""), (0, 0, ";"), (0, 1, "DELIMITER x")])
    }

    // MARK: Fuzzing

    static let pieces: [String] = [
        "SELECT", "a", "b.c", "t.", ".5", "1", "1.5", "1e", "1e+", "1e5", "0x1F", "0b01", "x'41", "x'4142'", "X'4'", "b'01'", "n'x'", "'", "''", "'a'", "'a''b'",
        "'a\\'b'", "\\", "\\N", "\"", "\"q\"", "\"\"", "`", "`n`", "``", "@", "@@", "@a", "@`x y`", "--", "-- ", "-- c\n", "-", "#", "# c\n", "/*", "*/", "/* c */",
        "/*! x */", "/*!", "/*M! y */", "/*/", "/", "*", "/**/", "<", "=", "<=>", "->", "->>", "!=", "||", ":=", ";", ";;", "; ", ",", "(", ")", "f(", " ", "  ", "\t",
        "\n", "\r\n", "\r", "\n\n", "\u{0}", "\u{0B}", "名", "é", "e\u{301}", "\u{1F600}", "ﬁ", "DELIMITER", "DELIMITER //", "\nDELIMITER //\n", "\nDELIMITER ;\n",
        "\ndelimiter $$\n", "//", "$$", "D", "d", "DELIMITE", "R //", "delimiter", "\nDELIMITER  \n", "IT", "\nDELIMITER IT\n", "\nDELIMITER '\n", "\nDELIMITER --\n",
        "\nDELIMITER #\n", "BEGIN SELECT 1; END", "INSERT INTO t VALUES (1, 'x');\n", "SELECT a.id FROM orders a WHERE a.x = 'y';\n",
    ]

    @Test(arguments: modes)
    func randomEditsKeepTheDocumentExact(mode: SQLLexingMode) async {
        let problems = await onDedicatedThread { () -> [String] in
            var problems: [String] = []
            for round in 0..<60 {
                var generator = SeededRandom(seed: UInt64(round) &* 7_919 &+ 13)
                problems += Self.fuzz(mode: mode, edits: 60, startPieces: Int.random(in: 0...60, using: &generator), &generator)
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.prefix(3))")
    }

    /// Many small edits in one long script, where reading must start and stop inside it.
    @Test(arguments: modes)
    func randomEditsInALongScript(mode: SQLLexingMode) async {
        let problems = await onDedicatedThread { () -> [String] in
            var generator = SeededRandom(seed: 4_242)
            return Self.fuzz(mode: mode, edits: 250, startPieces: 2_500, &generator)
        }
        #expect(problems.isEmpty, "\(problems.prefix(3))")
    }

    /// Letters typed one by one, as the editor does, and deleted again.
    @Test func typingAScriptKeyByKey() async {
        let problems = await onDedicatedThread { () -> [String] in
            let script = "SELECT 'a;b' AS \"c\", `d` FROM t -- x;\nWHERE a = 1.5e-3 /* y; */;\r\nDELIMITER //\nBEGIN x'41'; END//\nDELIMITER ;\nSELECT @`v`"
            var problems: [String] = []
            for mode in Self.modes {
                var document = SQLIncrementalDocument("SELECT 0; SELECT 9;\n", mode: mode)
                var position = 9
                for unit in script.utf16 {
                    document.replace(position..<position, with: [unit])
                    position += 1
                    problems += Self.problems(with: document, "typed up to \(position)")
                }
                while position > 9 {
                    position -= 1
                    document.replace(position..<(position + 1), with: [])
                    problems += Self.problems(with: document, "deleted down to \(position)")
                }
            }
            return problems
        }
        #expect(problems.isEmpty, "\(problems.prefix(3))")
    }

    // MARK: Time

    /// Whatever the length of the script, a key is read with its surroundings only.
    @Test func anEditReadsItsSurroundings() {
        let line = "SELECT a.id, b.name FROM orders a JOIN customers b ON a.id = b.id WHERE a.x = 'y';\n"
        var document = SQLIncrementalDocument(String(repeating: line, count: 3_000))
        for position in [3, document.length / 2, document.length] {
            document.replace(position..<position, with: [0x61])
            #expect(document.lastRead.count < 30, "\(position): \(document.lastRead)")
            #expect(document.isRead)
        }
    }

    /// A quote that opens a string changes everything behind it: that is read in portions, and the quote that closes it
    /// makes the rest known again at once.
    @Test func whatChangesUpToTheEndIsReadInPortions() {
        let line = "SELECT a.id, 'it' FROM orders a;\n"
        var document = SQLIncrementalDocument(String(repeating: line, count: 3_000))
        let whole = document.tokens
        document.replace(7..<7, with: [0x27], reading: 500)
        #expect(!document.isRead)
        #expect(document.readLength < 1_500)
        #expect(document.tokens == SQLLexer(units: document.units, mode: document.mode).tokens())
        document.replace(8..<8, with: [0x27], reading: 500)
        #expect(document.isRead)
        document.replace(7..<9, with: [], reading: 500)
        #expect(document.isRead)
        #expect(document.tokens == whole)

        document.replace(7..<7, with: [0x27], reading: 500)
        let visible = document.tokenIndices(in: 5_000..<5_100)
        #expect(!visible.isEmpty)
        #expect(document.readLength >= 5_100 && !document.isRead)
        while !document.isRead { document.readOn(10_000) }
        #expect(document.token(at: document.tokens.count) == nil)
    }

    // MARK: Checks

    /// Applies `edits` (offset, length, replacement) one after the other, in every mode.
    static func check(_ text: String, _ edits: [(Int, Int, String)], sourceLocation: SourceLocation = #_sourceLocation) {
        for mode in modes {
            var document = SQLIncrementalDocument(text, mode: mode)
            var problems: [String] = Self.problems(with: document, "at the start")
            for edit in edits {
                let range = edit.0..<(edit.0 + edit.1)
                let applied = document.replace(range, with: Array(edit.2.utf16))
                #expect(applied, "\(edit) does not fit", sourceLocation: sourceLocation)
                problems += Self.problems(with: document, "after \(edit)")
            }
            #expect(problems.isEmpty, "\(problems.prefix(2))", sourceLocation: sourceLocation)
        }
    }

    static func fuzz(mode: SQLLexingMode, edits: Int, startPieces: Int, _ generator: inout SeededRandom) -> [String] {
        var text: String = ""
        for _ in 0..<startPieces { text += pieces.randomElement(using: &generator) ?? "" }
        var document = SQLIncrementalDocument(text, mode: mode)
        var expected = Array(text.utf16)
        var problems: [String] = Self.problems(with: document, "at the start")
        for _ in 0..<edits where problems.isEmpty {
            let start = Int.random(in: 0...expected.count, using: &generator)
            let isLarge = Int.random(in: 0..<12, using: &generator) == 0
            let removed = min(expected.count - start, Int.random(in: 0...(isLarge ? 200 : 4), using: &generator))
            var inserted: String = ""
            for _ in 0..<Int.random(in: 0...(isLarge ? 12 : 2), using: &generator) { inserted += pieces.randomElement(using: &generator) ?? "" }
            let units = Array(inserted.utf16)
            let portion: Int = [0, 1, 20, 300, Int.max].randomElement(using: &generator) ?? 0
            expected.replaceSubrange(start..<(start + removed), with: units)
            document.replace(start..<(start + removed), with: units, reading: portion)
            switch Int.random(in: 0..<6, using: &generator) {
            case 0: document.readOn(Int.random(in: 0...200, using: &generator))
            case 1:
                let lower = Int.random(in: 0...expected.count, using: &generator)
                let upper = min(expected.count, lower + Int.random(in: 0...100, using: &generator))
                let found = document.tokenIndices(in: lower..<upper).compactMap { document.token(at: $0) }
                let overlapping = SQLLexer(units: expected, mode: mode).tokens().filter { $0.range.upperBound > lower && $0.range.lowerBound < upper }
                if found != overlapping { problems.append("tokens in \(lower)..<\(upper) after \(start), \(removed), \(inserted.debugDescription)") }
            default: break
            }
            if document.units != expected { problems.append("units differ after \(start), \(removed), \(inserted.debugDescription)") }
            problems += Self.problems(with: document, "after \(start), \(removed), \(inserted.debugDescription)")
        }
        return problems
    }

    /// What differs from the whole text's tokens and statements.
    static func problems(with document: SQLIncrementalDocument, _ when: String) -> [String] {
        let text = String(decoding: document.units, as: UTF16.self)
        let lexer = SQLLexer(units: document.units, mode: document.mode)
        var problems: [String] = []
        let tokens = lexer.tokens()
        if document.tokens != tokens { problems.append("tokens \(when): \(text.prefix(300).debugDescription)") }
        // What is known already is exact, too.
        var known = 0
        while let token = document.token(at: known) {
            if known >= tokens.count || tokens[known] != token { problems.append("token \(known) \(when): \(text.prefix(300).debugDescription)") }
            known += 1
        }
        let first = tokens.firstIndex { $0.range.upperBound > document.readLength } ?? tokens.count
        if known != first { problems.append("\(known) tokens known up to \(document.readLength), not \(first) \(when)") }
        // A lone surrogate cannot be in a String: the splitter is given what the document has only where they agree.
        guard Array(text.utf16) == document.units else { return problems }
        let statements = SQLStatementSplitter.split(text, mode: document.mode).map(\.range)
        if document.statements != statements {
            problems.append("statements \(when): \(document.statements) not \(statements): \(text.prefix(300).debugDescription)")
        }
        return problems
    }
}

/// SplitMix64: the same edits on every run.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

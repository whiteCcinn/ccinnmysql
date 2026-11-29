import Foundation

/// A dotted name as written, unquoted.
struct SyntaxPath {
    var parts: [String]
    /// It does not end with a dot.
    var isComplete = true
}

/// Reads a statement the way the server's grammar does, tolerant of everything unfinished. Reading all tokens gives the
/// outline; reading those before a cursor gives what may stand there: whoever reaches the end of the tokens while it
/// expects something notes it with `offer`, and the first note, the innermost, is the position.
///
/// Recovery: a word that cannot stand where it is ends what is being read, up to whoever knows it (`WHERE id IN (` is
/// closed by the `GROUP BY` after it); what nobody knows is skipped. Every step consumes a token or ends, so reading is
/// linear. Only parentheses recurse, and those nested deeper than `maxDepth` are skipped as a whole: the deepest reading
/// fits the 512 KB stack of a background thread, also in a debug build, whose frames are several times larger.
struct SyntaxReader {
    static let maxDepth = 32

    struct Found {
        var slot: CompletionPosition.Slot
        var keywords: [String]
        /// The block the position belongs to when it is not the one around the cursor.
        var block: Int?
        var isNewName = false
    }

    /// What has a body, by what it can run: a procedure or event, a function or trigger.
    enum Routine { case procedure, function }

    let source: SyntaxTokens
    var index = 0
    /// Open parentheses.
    var depth = 0
    var blocks: [SQLOutline.Block]
    /// The first note. In an array, not inline: in a debug build every call copies the reader onto the stack.
    private var notes: [Found] = []
    /// Words that can continue the keywords read last (`DROP` → `COLUMN`), offered before the rest.
    private var continuations: [String] = []
    /// The names the list being read holds so far.
    var listed: [[String]] = []
    /// Aggregate calls read in the current query, window functions not counted.
    var aggregates = 0
    /// The DELETE statements with several targets, or one before USING.
    var multiTableDeletes: Set<Int> = []
    /// The queries that have a GROUP BY.
    var groupedBlocks: Set<Int> = []
    /// What may follow the query of an INSERT or a view, at the depth it is read at.
    var queryTail: (depth: Int, keywords: [String])?
    /// What the next statement is nested in: a trigger's body sees the rows NEW and OLD.
    var statementNesting: (nesting: SQLOutline.Nesting, parent: Int?) = (.statement, nil)
    /// Whose body is being read, if any: there BEGIN starts no transaction.
    var routine: Routine?
    /// What encloses the statement being read in a body: BEGIN, IF, CASE, WHILE, LOOP, REPEAT.
    var openStatements: [String] = []
    /// Only DECLARE has been read since the last BEGIN.
    var takesDeclarations = false
    /// The BEGIN that comes next is of a DECLARE … HANDLER.
    var opensHandler = false

    init(_ source: SyntaxTokens) {
        self.source = source
        blocks = [SQLOutline.Block(verb: .other, range: 0..<source.lexer.units.count, parent: nil, nesting: .statement)]
    }

    // MARK: Tokens

    var atEnd: Bool { index >= source.count }
    var word: String { source.word(at: index) }
    var isName: Bool { source.isName(at: index) }

    func word(after offset: Int) -> String { source.word(at: index + offset) }

    mutating func next() {
        if index < source.count { index += 1 }
    }

    @discardableResult
    mutating func accept(_ expected: String) -> Bool {
        guard word == expected else { return false }
        next()
        return true
    }

    /// The name here, consumed.
    mutating func acceptName() -> String? {
        guard isName else { return nil }
        defer { next() }
        return source.name(at: index)
    }

    // MARK: Positions

    var found: Found? { notes.first }

    /// Notes what may stand at the end of the tokens, if this is it.
    mutating func offer(_ slot: CompletionPosition.Slot, _ keywords: [String] = [], block: Int? = nil, isNewName: Bool = false) {
        guard atEnd, notes.isEmpty else { return }
        let all = continuations + keywords
        notes = [Found(slot: slot == .nothing && !all.isEmpty ? .keywords : slot, keywords: all, block: block, isNewName: isNewName)]
    }

    /// `keywords` and nothing else. Its frame holds the slot, not that of the caller.
    mutating func offerKeywords(_ keywords: [String]) {
        offer(.nothing, keywords)
    }

    /// The longest of `phrases` that stands here, consumed. When the tokens end inside phrases, what completes them is
    /// offered, if it makes a phrase that `isOffered`: alone, or before what the caller offers if the words read are a
    /// phrase already.
    mutating func acceptPhrase(_ phrases: KeywordPhrases, offering isOffered: (String) -> Bool = { _ in true }) -> String? {
        guard phrases.starts.contains(word) else { return nil }
        var candidates = Array(phrases.texts.indices)
        var matched: Int?
        var length = 0
        while !atEnd {
            let current = word
            let remaining = candidates.filter { (candidate: Int) -> Bool in
                phrases.words[candidate].count > length && phrases.words[candidate][length] == current
            }
            guard !remaining.isEmpty else { break }
            candidates = remaining
            length += 1
            next()
            if let whole = candidates.first(where: { phrases.words[$0].count == length }) { matched = whole }
        }
        if atEnd {
            let longer = candidates.filter { phrases.words[$0].count > length && isOffered(phrases.texts[$0]) }
            let rests = longer.map { (candidate: Int) -> String in phrases.words[candidate].dropFirst(length).joined(separator: " ") }
            guard let matched, phrases.words[matched].count == length else {
                offer(.keywords, rests)
                return nil
            }
            continuations = rests
        }
        guard let matched else { return nil }
        // The words past the longest whole phrase may mean something else.
        index -= length - phrases.words[matched].count
        return phrases.texts[matched]
    }

    // MARK: Names

    /// `a.b.c` as far as it goes, the first name being here. After a trailing dot, `member` is offered.
    mutating func readPath(of member: CompletionPosition.Member) -> SyntaxPath {
        var path = SyntaxPath(parts: [source.name(at: index)])
        next()
        while word == "." {
            next()
            path.isComplete = false
            offer(.member(path: path.parts, of: member))
            guard source.isMember(at: index) else { return path }
            path.parts.append(source.name(at: index))
            path.isComplete = true
            next()
        }
        return path
    }

    // MARK: Parentheses

    /// Reads what stands between parentheses, the opening one being here. An unclosed one ends where `body` does.
    mutating func readParentheses(_ body: (inout SyntaxReader) -> Void) {
        guard accept("(") else { return }
        guard depth < Self.maxDepth else {
            skipToClosingParenthesis()
            return
        }
        depth += 1
        body(&self)
        // What stands after the parenthesis cannot stand in it.
        if atEnd { offerKeywords([]) }
        depth -= 1
        accept(")")
    }

    /// Skips the rest of an open parenthesis without looking at it.
    mutating func skipToClosingParenthesis() {
        var open = 1
        while !atEnd {
            let current = word
            next()
            if current == "(" { open += 1 }
            if current == ")" {
                open -= 1
                if open == 0 { return }
            }
        }
        offer(.operand(CompletionPosition.Operand(clause: .other, startsItem: false)), CompletionKeywords.valueStarters)
    }

    /// Skips a parenthesis whose content offers nothing.
    mutating func skipParentheses() {
        guard accept("(") else { return }
        offer(.nothing)
        var open = 1
        while !atEnd {
            let current = word
            next()
            if current == "(" { open += 1 }
            if current == ")" {
                open -= 1
                if open == 0 { return }
            }
        }
        offer(.nothing)
    }

    /// `( name, name, … )`, offering `slot` of the names so far, and `followers` after one. Ends at a word no list of
    /// names contains; what is no name is skipped.
    mutating func readNames(openers: [String] = [], followers: [String] = [],
                            _ slot: ([String]) -> CompletionPosition.Slot) -> [String] {
        var names: [String] = []
        readParentheses { (reader: inout SyntaxReader) -> Void in
            reader.offer(slot(names), openers)
            while !reader.atEnd, reader.word != ")" {
                if reader.isName {
                    let path = reader.readPath(of: .column)
                    if path.isComplete, let last = path.parts.last { names.append(last) }
                    // `KEY (a(10) DESC, b)`
                    reader.skipParentheses()
                    reader.offer(.keywords, followers)
                } else if reader.accept(",") {
                    reader.offer(slot(names))
                } else if reader.endsParentheses || reader.word == "AS" {
                    return
                } else {
                    let isFollower = followers.contains(reader.word)
                    reader.skipAnything()
                    reader.offer(.nothing, isFollower ? [] : followers)
                }
            }
        }
        return names
    }

    /// A word that no parenthesis contains: the parenthesis here is unclosed.
    var endsParentheses: Bool {
        let current = word
        if CompletionKeywords.queryClauses.contains(current) { return true }
        if current == "LEFT" || current == "RIGHT" { return word(after: 1) == "JOIN" || word(after: 1) == "OUTER" }
        return current == "VALUES" || current == "SET" || current == ";"
    }

    /// Skips one token, or a whole parenthesis.
    mutating func skipAnything() {
        if word == "(" { skipParentheses() } else { next() }
    }

    // MARK: Blocks

    mutating func openBlock(_ verb: SQLOutline.Verb, nesting: SQLOutline.Nesting, parent: Int?) -> Int {
        let end = source.lexer.units.count
        blocks.append(SQLOutline.Block(verb: verb, range: min(source.start(of: index), end)..<end, parent: parent, nesting: nesting))
        return blocks.count - 1
    }

    /// Ends a block before the token here. The statement's own block covers the statement to its end.
    mutating func closeBlock(_ block: Int) {
        guard block > 0, blocks.indices.contains(block), !atEnd else { return }
        let lower = blocks[block].range.lowerBound
        blocks[block].range = lower..<max(lower, min(source.start(of: index), blocks[block].range.upperBound))
    }

    /// From the token at `first` to the one before this.
    func range(from first: Int) -> Range<Int> {
        let lower = source.start(of: first)
        return lower..<max(lower, source.end(of: index - 1))
    }

    // MARK: Statements

    /// Reads every statement of the tokens: one, unless a `;` is missing or a routine's body has several.
    mutating func readStatements() {
        var block = 0
        while true {
            let start = index
            depth = 0
            readStatement(block)
            if atEnd { return }
            let isSeparated = accept(";")
            if !isSeparated, index == start { next() }
            if atEnd {
                if isSeparated { offer(.statementStart, starters()) }
                return
            }
            block = openStatementBlock(after: block)
        }
    }

    /// The block of the next statement. One that only held words around statements (`BEGIN`, `THEN`) is used again.
    private mutating func openStatementBlock(after previous: Int) -> Int {
        let last = blocks.count - 1
        let isUnused = blocks[last].verb == .other && blocks[last].sources.isEmpty && blocks[last].commonTables.isEmpty
        if isUnused, last == 0 || blocks[last].nesting == statementNesting.nesting, blocks[last].parent == statementNesting.parent {
            let lower = blocks[last].range.lowerBound
            blocks[last].range = lower..<max(lower, source.lexer.units.count)
            return last
        }
        closeBlock(previous)
        return openBlock(.other, nesting: statementNesting.nesting, parent: statementNesting.parent)
    }
}

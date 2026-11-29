import Foundation

/// The two sides of the JOIN whose condition the cursor is in, found in the tokens. JOIN binds tighter than the comma, a
/// parenthesised join is one side, and of nested joins (`a LEFT JOIN b JOIN c ON … ON …`) each ON closes the last one open.
struct JoinSides: Equatable {
    /// Where the sources of both sides start, and where those of the right side do (text offsets).
    let start: Int
    let right: Int

    /// A source a condition here can name, before `limit`.
    func contains(_ source: SQLOutline.Source, before limit: Int) -> Bool {
        source.range.lowerBound >= start && source.range.upperBound <= limit
    }

    func isRight(_ source: SQLOutline.Source) -> Bool { source.range.lowerBound >= right }

    /// Of the ON or USING the cursor is after; `nil` when there is none in its block.
    static func ofCondition(in context: CompletionContext) -> JoinSides? {
        let reader = Reader(context)
        guard let condition = reader.conditionAroundCursor() else { return nil }
        return reader.sides(endingAt: condition, isOpen: true)
    }

    /// Of a join that is only being written: `JOIN |`. Its right side is what comes.
    static func ofNextJoin(in context: CompletionContext) -> JoinSides? {
        let reader = Reader(context)
        guard let join = reader.joinBeforeCursor() else { return nil }
        return reader.sides(endingAt: join, isOpen: false)
    }

    private struct Reader {
        let context: CompletionContext
        /// The first token of the cursor's block, and the first that does not end before the cursor.
        let lower: Int
        let upper: Int

        init(_ context: CompletionContext) {
            self.context = context
            let blockStart = context.block?.range.lowerBound ?? 0
            lower = context.tokenIndex(at: blockStart)
            upper = max(lower, context.tokenIndex(at: context.cursor))
        }

        // MARK: Tokens

        private var tokens: [SQLToken] { context.tokens }

        private func word(_ index: Int) -> String {
            guard tokens.indices.contains(index) else { return "" }
            switch tokens[index].kind {
            case .keyword:
                // `t.on`
                return index > 0 && context.isPunctuation(tokens[index - 1], 0x2E) ? "" : context.lexer.text(of: tokens[index]).uppercased()
            case .punctuation:
                if context.isPunctuation(tokens[index], 0x28) { return "(" }
                if context.isPunctuation(tokens[index], 0x29) { return ")" }
                return context.isPunctuation(tokens[index], 0x2C) ? "," : ""
            default:
                return ""
            }
        }

        /// Words a list of sources starts after.
        private static let listStarts: Set<String> = ["FROM", "UPDATE", "INTO", "TABLE"]
        /// Words that end a list of sources.
        private static let listEnds: Set<String> = ["WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "WINDOW", "SET", "SELECT", "UNION", "EXCEPT", "INTERSECT"]

        private func isJoin(_ index: Int) -> Bool { word(index) == "JOIN" || word(index) == "STRAIGHT_JOIN" }

        // MARK: The condition at the cursor

        /// The ON or USING around the cursor, however many parentheses of an expression are between.
        func conditionAroundCursor() -> Int? {
            var depth = 0
            for index in stride(from: upper - 1, through: lower, by: -1) {
                switch word(index) {
                case ")": depth += 1
                case "(": depth = max(0, depth - 1)
                case "ON" where depth == 0, "USING" where depth == 0: return index
                case let word where depth == 0 && Self.listEnds.contains(word): return nil
                default: break
                }
            }
            return nil
        }

        /// The JOIN right before the cursor.
        func joinBeforeCursor() -> Int? { isJoin(upper - 1) ? upper - 1 : nil }

        // MARK: Sides

        /// A JOIN that has no condition yet.
        private struct Open {
            let join: Int
            /// LEFT and RIGHT cannot do without one.
            let needsCondition: Bool
        }

        /// The sides of the join whose ON (or, not yet open, whose JOIN) is at `end`.
        func sides(endingAt end: Int, isOpen: Bool) -> JoinSides {
            let first = startOfReferences(before: end)
            var open = openJoins(from: first, to: end)
            let own = isOpen ? open.popLast() : nil
            var start = offset(first)
            if let outer = open.last, outer.needsCondition || (isOpen && hasAnotherCondition(after: end)) { start = offset(outer.join + 1) }
            return JoinSides(start: start, right: own.map { offset($0.join) } ?? context.cursor)
        }

        private func offset(_ index: Int) -> Int { tokens.indices.contains(index) ? tokens[index].range.lowerBound : context.cursor }

        /// Where the joined tables around `end` start: after FROM, a comma, or the parenthesis that holds them.
        private func startOfReferences(before end: Int) -> Int {
            var depth = 0
            for index in stride(from: end - 1, through: lower, by: -1) {
                switch word(index) {
                case ")": depth += 1
                case "(":
                    if depth == 0 { return index + 1 }
                    depth -= 1
                case "," where depth == 0: return index + 1
                case let word where depth == 0 && Self.listStarts.contains(word): return index + 1
                default: break
                }
            }
            return lower
        }

        /// The joins from `first` on that no ON or USING before `end` has closed.
        private func openJoins(from first: Int, to end: Int) -> [Open] {
            var open: [Open] = []
            var depth = 0
            for index in first..<max(first, end) {
                switch word(index) {
                case "(": depth += 1
                case ")": depth -= 1
                case "ON" where depth == 0, "USING" where depth == 0: _ = open.popLast()
                default:
                    guard depth == 0, isJoin(index), let needsCondition = condition(ofJoinAt: index) else { continue }
                    open.append(Open(join: index, needsCondition: needsCondition))
                }
            }
            return open
        }

        /// Whether the JOIN at `index` must have a condition; `nil` when it has none.
        private func condition(ofJoinAt index: Int) -> Bool? {
            var position = index - 1
            var isOuter = false
            while MergedColumns.joinWords.contains(word(position)) || word(position) == "NATURAL" || word(position) == "CROSS" {
                if word(position) == "NATURAL" || word(position) == "CROSS" { return nil }
                if word(position) == "LEFT" || word(position) == "RIGHT" { isOuter = true }
                position -= 1
            }
            return isOuter
        }

        /// `ON … ON …`: the condition after the one at `end` closes a join around this one.
        private func hasAnotherCondition(after end: Int) -> Bool {
            var depth = 0
            for index in (end + 1)..<max(end + 1, tokens.count) {
                let word = word(index)
                switch word {
                case "(": depth += 1
                case ")":
                    depth -= 1
                    if depth < 0 { return false }
                case "ON" where depth == 0, "USING" where depth == 0: return true
                case ",": if depth == 0 { return false }
                default: if depth == 0, isJoin(index) || Self.listEnds.contains(word) { return false }
                }
            }
            return false
        }
    }
}

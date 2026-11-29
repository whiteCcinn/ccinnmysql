import Foundation

/// Short aliases for completed tables.
enum TableAliases {
    /// The initials of the table's words (`order_items` → `oi`), numbered until it is none of `taken` (lower-cased names)
    /// and no reserved word.
    static func alias(for table: String, taken: Set<String>) -> String {
        let base = initials(of: table)
        var candidate = base
        var number = 2
        while taken.contains(candidate) || isWord(candidate) {
            candidate = base + String(number)
            number += 1
        }
        return candidate
    }

    /// Lower-case ASCII letters of the words' starts; `t` for a name that has none.
    private static func initials(of table: String) -> String {
        var bytes: [UInt8] = []
        var startsWord: [Bool] = []
        CompletionLetters.append(table, to: &bytes, startsWord: &startsWord)
        let letters = zip(bytes, startsWord).filter { $1 && $0 >= 0x61 && $0 <= 0x7A }.map(\.0)
        return letters.isEmpty ? "t" : String(decoding: letters.prefix(8), as: UTF8.self)
    }

    /// Words the server or a reader would take for something else.
    private static func isWord(_ alias: String) -> Bool {
        let word = alias.uppercased()
        return SQLKeywords.reserved.contains(word) || SQLKeywords.all.contains(word)
    }
}

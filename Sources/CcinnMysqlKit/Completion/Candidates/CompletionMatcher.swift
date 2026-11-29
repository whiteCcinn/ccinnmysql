import Foundation

/// How well a label matches the typed letters, worst first.
enum CompletionMatch: Int, Comparable, Sendable {
    case none
    /// The letters in order, starting at a word (`ordtm` → `order_items`; three letters or more), or word prefixes in
    /// order that start at a later word. Also every label when nothing is typed.
    case letters
    /// Three letters or more anywhere (`ecord` → `payment_record`).
    case substring
    /// A later word starts with the letters (`crm` → `dw_crm_hour`).
    case laterWord
    /// Prefixes of words in order, the first word's included (`oit` → `order_items`, `custid` → `customer_id`).
    case words
    case prefix
    case whole

    static func < (lhs: CompletionMatch, rhs: CompletionMatch) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The typed letters, prepared to be matched against many labels.
struct CompletionNeedle: Sendable {
    /// Lower-cased UTF-8.
    let bytes: [UInt8]
    let letters: UInt64

    init(_ typed: String) {
        var bytes: [UInt8] = []
        CompletionLetters.append(typed, to: &bytes)
        self.bytes = bytes
        letters = CompletionLetters.mask(of: bytes[...])
    }

    var isEmpty: Bool { bytes.isEmpty }
}

/// Labels prepared for matching: lower-cased UTF-8, one after the other in one buffer, with where their words start.
struct CompletionKeys: Sendable {
    private(set) var bytes: [UInt8] = []
    private(set) var startsWord: [Bool] = []
    private var ends: [Int] = []
    /// Which letters each label has, to turn most labels away with one comparison.
    private var letters: [UInt64] = []
    /// One number per label, to look its usage up by.
    private var hashes: [UInt64] = []
    /// Labels longer than what is matched of them.
    private var cut: Set<Int> = []

    /// As much of a label as is matched: more than any name has (64 characters).
    static let maxLabelBytes = 256

    var count: Int { ends.count }

    mutating func reserve(labels: Int, bytes byteCount: Int) {
        ends.reserveCapacity(labels)
        letters.reserveCapacity(labels)
        hashes.reserveCapacity(labels)
        bytes.reserveCapacity(byteCount)
        startsWord.reserveCapacity(byteCount)
    }

    mutating func append(_ label: some StringProtocol) {
        let start = bytes.count
        if label.utf8.count > Self.maxLabelBytes {
            CompletionLetters.append(Self.prefix(of: label), to: &bytes, startsWord: &startsWord)
            cut.insert(ends.count)
        } else {
            CompletionLetters.append(label, to: &bytes, startsWord: &startsWord)
        }
        ends.append(bytes.count)
        letters.append(CompletionLetters.mask(of: bytes[start...]))
        hashes.append(CompletionLetters.hash(of: bytes[start...]))
    }

    private static func prefix(of label: some StringProtocol) -> String {
        var prefix = String.UnicodeScalarView()
        var length = 0
        for scalar in label.unicodeScalars {
            length += UTF8.width(scalar)
            guard length <= maxLabelBytes else { break }
            prefix.append(scalar)
        }
        return String(prefix)
    }

    /// The same for equal labels, whatever their letter case.
    func hash(at index: Int) -> UInt64 { hashes.indices.contains(index) ? hashes[index] : 0 }

    /// The bytes of label `index`; empty for an index out of range.
    func range(at index: Int) -> Range<Int> {
        guard ends.indices.contains(index) else { return 0..<0 }
        return (index == 0 ? 0 : ends[index - 1])..<ends[index]
    }

    func match(_ index: Int, _ needle: CompletionNeedle) -> CompletionMatch {
        guard ends.indices.contains(index) else { return .none }
        guard needle.letters & ~letters[index] == 0 else { return .none }
        let start = index == 0 ? 0 : ends[index - 1]
        let match = CompletionMatcher.match(bytes, startsWord, start..<ends[index], needle.bytes)
        return match == .whole && !cut.isEmpty && cut.contains(index) ? .prefix : match
    }
}

/// Lower-casing and word boundaries of labels. Scalar by scalar, so a lower-cased byte maps back to its place in the
/// label (`String.lowercased()` depends on context).
enum CompletionLetters {
    static func append(_ text: some StringProtocol, to bytes: inout [UInt8]) {
        var ignored: [Bool] = []
        append(text, to: &bytes, startsWord: &ignored)
    }

    /// A word starts at a letter or digit after anything else (or at the text's start), and at a camel hump.
    static func append(_ text: some StringProtocol, to bytes: inout [UInt8], startsWord: inout [Bool]) {
        guard text.utf8.allSatisfy({ $0 < 0x80 }) else { return appendScalars(text, to: &bytes, startsWord: &startsWord) }
        var previous: UInt8 = 0x20
        var pending: UInt8?
        func flush(_ unit: UInt8, next: UInt8) {
            let hump = isUpper(unit) && (isLower(previous) || isDigit(previous) || (isUpper(previous) && isLower(next)))
            startsWord.append((isWord(unit) && !isWord(previous)) || hump)
            bytes.append(isUpper(unit) ? unit | 0x20 : unit)
            previous = unit
        }
        for unit in text.utf8 {
            if let current = pending { flush(current, next: unit) }
            pending = unit
        }
        if let current = pending { flush(current, next: 0x20) }
    }

    private static func appendScalars(_ text: some StringProtocol, to bytes: inout [UInt8], startsWord: inout [Bool]) {
        var previousIsWord = false
        var previousIsLower = false
        for scalar in text.unicodeScalars {
            let word = isWord(scalar)
            let upper = scalar.properties.isUppercase
            let starts = (word && !previousIsWord) || (upper && previousIsLower)
            for (offset, byte) in scalar.properties.lowercaseMapping.utf8.enumerated() {
                bytes.append(byte)
                startsWord.append(starts && offset == 0)
            }
            previousIsWord = word
            previousIsLower = word && !upper
        }
    }

    /// For every lower-cased byte of `label`, and one past the last, its UTF-16 offset in the label.
    static func utf16Offsets(of label: some StringProtocol) -> [Int] {
        var offsets: [Int] = []
        var position = 0
        for scalar in label.unicodeScalars {
            for _ in scalar.properties.lowercaseMapping.utf8 { offsets.append(position) }
            position += scalar.value > 0xFFFF ? 2 : 1
        }
        offsets.append(position)
        return offsets
    }

    /// FNV-1a.
    static func hash(of bytes: ArraySlice<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }
        return hash
    }

    /// One bit per ASCII letter and digit; other units share the remaining bits.
    static func mask(of bytes: ArraySlice<UInt8>) -> UInt64 {
        var mask: UInt64 = 0
        for byte in bytes {
            let bit: UInt8
            switch byte {
            case 0x61...0x7A: bit = byte - 0x61
            case 0x30...0x39: bit = byte - 0x30 + 26
            case 0x80...: bit = 48 + (byte & 0x0F)
            default: bit = 36 + byte % 12
            }
            mask |= 1 << UInt64(bit)
        }
        return mask
    }

    /// ASCII letters and digits, and every non-ASCII unit.
    static func isWord(_ unit: UInt8) -> Bool { unit >= 0x80 || isLower(unit) || isUpper(unit) || isDigit(unit) }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool { !scalar.isASCII || isWord(UInt8(truncatingIfNeeded: scalar.value)) }

    static func isDigit(_ unit: UInt8) -> Bool { unit >= 0x30 && unit <= 0x39 }

    private static func isLower(_ unit: UInt8) -> Bool { unit >= 0x61 && unit <= 0x7A }

    private static func isUpper(_ unit: UInt8) -> Bool { unit >= 0x41 && unit <= 0x5A }
}

/// Matches typed letters against labels by words and camel humps.
enum CompletionMatcher {
    static func match(_ label: String, _ needle: CompletionNeedle) -> CompletionMatch {
        var keys = CompletionKeys()
        keys.append(label)
        return keys.match(0, needle)
    }

    /// The class of the label in `bytes[range]`.
    static func match(_ bytes: [UInt8], _ startsWord: [Bool], _ range: Range<Int>, _ needle: [UInt8]) -> CompletionMatch {
        guard let first = needle.first else { return .letters }
        guard needle.count <= range.count, bytes.indices.contains(range.lowerBound) else { return .none }
        if bytes[range.lowerBound] == first {
            if hasPrefix(bytes, range, needle, at: range.lowerBound) { return needle.count == range.count ? .whole : .prefix }
            if followsWords(bytes, startsWord, range, needle, fromAnyWord: false) { return .words }
        }
        var firstAnchor: Int?
        for index in range where startsWord[index] && bytes[index] == first {
            if hasPrefix(bytes, range, needle, at: index) { return .laterWord }
            if firstAnchor == nil { firstAnchor = index }
        }
        if needle.count >= 3, substring(bytes, range, needle) != nil { return .substring }
        guard let anchor = firstAnchor, needle.count >= 2 else { return .none }
        if followsWords(bytes, startsWord, range, needle, fromAnyWord: true) { return .letters }
        return needle.count >= 3 && isSubsequence(bytes, anchor..<range.upperBound, needle) ? .letters : .none
    }

    /// The parts of `label` (UTF-16) the letters matched, ascending and not touching; empty when they do not match.
    static func matchedRanges(in label: some StringProtocol, _ needle: CompletionNeedle) -> [Range<Int>] {
        guard !needle.isEmpty else { return [] }
        var keys = CompletionKeys()
        keys.append(label)
        let range = keys.range(at: 0)
        let positions: [Int]
        switch keys.match(0, needle) {
        case .none:
            return []
        case .whole, .prefix:
            positions = Array(0..<needle.bytes.count)
        case .words:
            positions = wordPositions(keys.bytes, keys.startsWord, range, needle.bytes, fromAnyWord: false) ?? []
        case .laterWord:
            let start = range.first { keys.startsWord[$0] && hasPrefix(keys.bytes, range, needle.bytes, at: $0) }
            positions = start.map { Array($0..<($0 + needle.bytes.count)) } ?? []
        case .substring:
            positions = substring(keys.bytes, range, needle.bytes).map { Array($0..<($0 + needle.bytes.count)) } ?? []
        case .letters:
            positions = wordPositions(keys.bytes, keys.startsWord, range, needle.bytes, fromAnyWord: true)
                ?? letterPositions(keys.bytes, keys.startsWord, range, needle.bytes)
        }
        return merged(positions, offsets: CompletionLetters.utf16Offsets(of: label))
    }

    private static func merged(_ positions: [Int], offsets: [Int]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for position in positions where position + 1 < offsets.count {
            let start = offsets[position]
            // A scalar of several bytes ends where the next one starts.
            var next = position + 1
            while next + 1 < offsets.count, offsets[next] == start { next += 1 }
            let end = max(offsets[next], start)
            if let last = ranges.last, last.upperBound >= start {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, end)
            } else if end > start {
                ranges.append(start..<end)
            }
        }
        return ranges
    }

    // MARK: Words in order

    /// Whether `needle` is made of prefixes of words of the label, in order; of the first word too unless `fromAnyWord`.
    /// Bit `i` of `reached` says that the words so far can account for the needle's first `i` bytes.
    private static func followsWords(_ bytes: [UInt8], _ startsWord: [Bool], _ range: Range<Int>, _ needle: [UInt8],
                                     fromAnyWord: Bool) -> Bool {
        guard needle.count < UInt64.bitWidth else { return false }
        let goal: UInt64 = 1 << UInt64(needle.count)
        var reached: UInt64 = 1
        for index in range where startsWord[index] {
            var next = fromAnyWord || index > range.lowerBound ? reached : 0
            var pending = reached
            while pending != 0 {
                let from = pending.trailingZeroBitCount
                pending &= pending - 1
                var taken = from
                if from > 0, from < needle.count, index > range.lowerBound, isSeparator(needle[from], bytes[index - 1]) {
                    taken += 1
                    next |= 1 << UInt64(taken)
                }
                var position = index
                while taken < needle.count, position < range.upperBound, bytes[position] == needle[taken],
                      continuesWord(bytes, startsWord, position, from: index) {
                    taken += 1
                    position += 1
                    next |= 1 << UInt64(taken)
                }
            }
            if next & goal != 0 { return true }
            reached = next
            if reached == 0 { return false }
        }
        return false
    }

    /// The label's positions that `followsWords` accounts for, in order.
    private static func wordPositions(_ bytes: [UInt8], _ startsWord: [Bool], _ range: Range<Int>, _ needle: [UInt8],
                                      fromAnyWord: Bool) -> [Int]? {
        guard needle.count < UInt64.bitWidth else { return nil }
        /// For each reached length of the needle, the length before the word that reached it, and the label's position there.
        var parent = [(from: Int, start: Int)?](repeating: nil, count: needle.count + 1)
        var reached = [Int]()
        for index in range where startsWord[index] {
            var sources = reached
            if fromAnyWord || index == range.lowerBound { sources.append(0) }
            for from in sources {
                var taken = from
                var position = index
                if from > 0, from < needle.count, isSeparator(needle[from], bytes[index - 1]) {
                    position = index - 1
                }
                let start = position
                while taken < needle.count, position < range.upperBound, bytes[position] == needle[taken],
                      position < index || continuesWord(bytes, startsWord, position, from: index) {
                    taken += 1
                    position += 1
                    if parent[taken] == nil {
                        parent[taken] = (from, start)
                        reached.append(taken)
                    }
                }
            }
            if parent[needle.count] != nil { break }
        }
        var positions: [Int] = []
        var length = needle.count
        while length > 0 {
            guard let step = parent[length], step.from < length else { return nil }
            positions.insert(contentsOf: step.start..<(step.start + length - step.from), at: 0)
            length = step.from
        }
        return positions
    }

    /// Every position belongs to one word, so no letter of the label counts twice; a separator belongs to the word after it.
    private static func continuesWord(_ bytes: [UInt8], _ startsWord: [Bool], _ position: Int, from start: Int) -> Bool {
        position == start || (!startsWord[position] && CompletionLetters.isWord(bytes[position]))
    }

    private static func isSeparator(_ typed: UInt8, _ unit: UInt8) -> Bool { typed == unit && !CompletionLetters.isWord(unit) }

    // MARK: Letters

    private static func hasPrefix(_ bytes: [UInt8], _ range: Range<Int>, _ needle: [UInt8], at start: Int) -> Bool {
        guard range.upperBound - start >= needle.count else { return false }
        for offset in needle.indices where bytes[start + offset] != needle[offset] { return false }
        return true
    }

    private static func substring(_ bytes: [UInt8], _ range: Range<Int>, _ needle: [UInt8]) -> Int? {
        range.first { hasPrefix(bytes, range, needle, at: $0) }
    }

    private static func isSubsequence(_ bytes: [UInt8], _ range: Range<Int>, _ needle: [UInt8]) -> Bool {
        var remaining = 0
        for index in range {
            guard remaining < needle.count else { return true }
            if bytes[index] == needle[remaining] { remaining += 1 }
        }
        return remaining == needle.count
    }

    private static func letterPositions(_ bytes: [UInt8], _ startsWord: [Bool], _ range: Range<Int>, _ needle: [UInt8]) -> [Int] {
        guard let anchor = range.first(where: { startsWord[$0] && bytes[$0] == needle.first }) else { return [] }
        var positions: [Int] = []
        for index in anchor..<range.upperBound where positions.count < needle.count && bytes[index] == needle[positions.count] {
            positions.append(index)
        }
        return positions
    }
}

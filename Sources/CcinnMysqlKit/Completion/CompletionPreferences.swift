import Foundation

/// Settings ▸ General ▸ SQL completion.
public struct CompletionPreferences: Sendable, Equatable {
    /// Where each is stored in `UserDefaults`, and in a settings backup.
    public enum Key {
        public static let whileTyping = "completionWhileTyping"
        public static let keywordCase = "completionKeywordCase"
        public static let qualification = "completionQualification"
        public static let tableAliases = "completionTableAliases"
    }

    /// Off: the list opens only when asked for (⌃Space).
    public var suggestsWhileTyping = true
    public var keywordCase: CompletionOptions.KeywordCase = .followStatement
    public var qualification: CompletionOptions.Qualification = .whenAmbiguous
    public var addsTableAliases = false

    public init() {}

    /// As stored; what is not set, or not a value of its setting, keeps its default.
    public init(_ defaults: UserDefaults) {
        if let stored = defaults.object(forKey: Key.whileTyping) as? Bool { suggestsWhileTyping = stored }
        if let stored = defaults.string(forKey: Key.keywordCase).flatMap(CompletionOptions.KeywordCase.init(rawValue:)) { keywordCase = stored }
        if let stored = defaults.string(forKey: Key.qualification).flatMap(CompletionOptions.Qualification.init(rawValue:)) { qualification = stored }
        if let stored = defaults.object(forKey: Key.tableAliases) as? Bool { addsTableAliases = stored }
    }

    public static var current: CompletionPreferences { CompletionPreferences(.standard) }

    public func options(lexingMode: SQLLexingMode, usage: CompletionUsage) -> CompletionOptions {
        CompletionOptions(keywordCase: keywordCase, qualification: qualification, addsTableAliases: addsTableAliases, lexingMode: lexingMode,
                          usage: usage)
    }
}

import CcinnMysqlKit
import SwiftUI

/// Settings ▸ General ▸ SQL completion (see `CompletionPreferences`).
struct CompletionSettingsSection: View {
    @AppStorage(CompletionPreferences.Key.whileTyping) private var suggestsWhileTyping = true
    @AppStorage(CompletionPreferences.Key.keywordCase) private var keywordCase = CompletionOptions.KeywordCase.followStatement.rawValue
    @AppStorage(CompletionPreferences.Key.qualification) private var qualification = CompletionOptions.Qualification.whenAmbiguous.rawValue
    @AppStorage(CompletionPreferences.Key.tableAliases) private var addsTableAliases = false

    var body: some View {
        Section("SQL completion") {
            Toggle("Suggest while typing", isOn: $suggestsWhileTyping)
                .help("Off: suggestions appear only when asked for (⌃Space).")
            Picker("Keywords", selection: $keywordCase) {
                ForEach(CompletionOptions.KeywordCase.allCases, id: \.rawValue) { Text($0.settingName).tag($0.rawValue) }
            }
            Picker("Qualify columns", selection: $qualification) {
                ForEach(CompletionOptions.Qualification.allCases, id: \.rawValue) { Text($0.settingName).tag($0.rawValue) }
            }
            .help("Whether a completed column is written with its table's alias or name.")
            Toggle("Add aliases to completed tables", isOn: $addsTableAliases)
        }
    }
}

extension CompletionOptions.KeywordCase {
    var settingName: String {
        switch self {
        case .followStatement: "As in the statement"
        case .upper: "UPPER"
        case .lower: "lower"
        }
    }
}

extension CompletionOptions.Qualification {
    var settingName: String {
        switch self {
        case .whenAmbiguous: "When ambiguous"
        case .always: "Always"
        case .never: "Never"
        }
    }
}

import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Recording", systemImage: "record.circle") { RecordingSettings() }
            Tab("Transcript", systemImage: "text.quote") { TranscriptSettings() }
            Tab("Summary", systemImage: "list.bullet.rectangle") { SummarySettings() }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RecordingSettings: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Picker("Stop after silence", selection: $model.autoStopSilenceMinutes) {
                    Text("Never").tag(0)
                    ForEach([2, 5, 10, 15, 30], id: \.self) { Text("\($0) min").tag($0) }
                }
                Picker("Longest recording", selection: $model.maxRecordingHours) {
                    Text("No limit").tag(0)
                    ForEach([1, 2, 3, 4, 6, 8], id: \.self) { Text("\($0) h").tag($0) }
                }
            } footer: {
                Text("Audio is saved every minute. Recording also stops and saves when the Mac goes to sleep or the app quits. Interrupted recordings are recovered on next launch.")
            }
            Section {
                LabeledContent("Saved recordings") {
                    Button("Open Folder") { NSWorkspace.shared.open(Meeting.root) }
                }
            }
        }
    }
}

private struct TranscriptSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var locales: [Locale] = []

    var body: some View {
        Form {
            Section {
                Picker("Meeting language", selection: $model.localeID) {
                    ForEach(locales, id: \.identifier) { l in
                        Text(Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier)
                            .tag(l.identifier)
                    }
                    if !locales.contains(where: { $0.identifier == model.localeID }) {
                        Text(Locale.current.localizedString(forIdentifier: model.localeID) ?? model.localeID).tag(model.localeID)
                    }
                }
            } footer: {
                Text("Transcribed on this Mac. A language downloads the first time you use it.")
            }
        }
        .task { locales = await Transcriber.supportedLocales() }
    }
}

private struct SummarySettings: View {
    @EnvironmentObject var model: AppModel
    @State private var apiKey = Keychain.load() ?? ""
    @State private var saved = false

    var body: some View {
        Form {
            Section {
                Picker("Summarize with", selection: $model.summaryEngine) {
                    ForEach(SummaryEngine.allCases) { e in Text(e.label).tag(e.rawValue) }
                }
            } footer: {
                if model.summaryEngine == SummaryEngine.claude.rawValue {
                    Text("The transcript is sent to Anthropic. Audio stays on this Mac.")
                } else if let reason = LocalSummarizer.unavailableReason {
                    Text(reason).foregroundStyle(.orange)
                } else {
                    Text("Runs on this Mac at no cost. Less detailed than Claude on long meetings.")
                }
            }
            if model.summaryEngine == SummaryEngine.claude.rawValue {
                Section {
                    SecureField("Anthropic API key", text: $apiKey).onChange(of: apiKey) { saved = false }
                    HStack {
                        if saved { Label("Saved to Keychain", systemImage: "checkmark").foregroundStyle(.secondary) }
                        Spacer()
                        Button("Save Key") { Keychain.save(apiKey); saved = true }
                    }
                } footer: {
                    Text("Uses \(Summarizer.model). Get a key at console.anthropic.com.")
                }
            }
        }
    }
}

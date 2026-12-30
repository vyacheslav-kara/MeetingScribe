import AppKit
import SwiftUI

@main
struct MeetingScribeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared
    @StateObject private var recorder = AppModel.shared.recorder

    var body: some Scene {
        WindowGroup("MeetingScribe") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.recorder)
                .frame(minWidth: 820, minHeight: 520)
        }
        Settings {
            SettingsView().environmentObject(model)
        }
        // Red dot in the menu bar while recording, so it's hard to forget.
        MenuBarExtra(isInserted: .constant(recorder.isRecording)) {
            MenuBarContent().environmentObject(model).environmentObject(recorder)
        } label: {
            Image(systemName: "record.circle.fill")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Quitting while recording: finalize the audio first, and process it on next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        guard model.isRecording else { return .terminateNow }
        Task { @MainActor in
            await model.stopForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        if let start = recorder.startedAt {
            Text("Recording since \(start.formatted(date: .omitted, time: .shortened))")
        }
        Button("Stop & Summarize") { Task { await model.stopRecording() } }
        Divider()
        Button("Open MeetingScribe") {
            NSApp.activate()
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section("Meetings") {
                    ForEach(model.meetings) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.title).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(m.date.formatted(date: .abbreviated, time: .shortened))
                                Text("·")
                                Text(Transcriber.timestamp(m.duration))
                                Spacer()
                                StatusBadge(status: m.status)
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(m.id)
                        .contextMenu {
                            Button("Show in Finder") { model.reveal(m) }
                            Button("Move to Trash", role: .destructive) { model.delete(m) }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 280)
        } detail: {
            VStack(spacing: 0) {
                RecordBar()
                Divider()
                if let busy = model.busy {
                    HStack { ProgressView().controlSize(.small); Text(busy) }
                        .padding(8)
                }
                if let err = model.errorMessage {
                    Text(err).foregroundStyle(.red).textSelection(.enabled).padding(8)
                }
                if let id = model.selection, let m = model.meetings.first(where: { $0.id == id }) {
                    MeetingDetail(meeting: m)
                } else {
                    ContentUnavailableView("No meeting selected",
                                           systemImage: "waveform",
                                           description: Text("Start a recording, or pick a past meeting."))
                }
            }
        }
    }
}

struct StatusBadge: View {
    let status: String
    var body: some View {
        let (label, color): (String, Color) = switch status {
        case "summarized": ("Summary", .green)
        case "transcribed": ("Transcript", .blue)
        case "recorded": ("Audio", .orange)
        case "error": ("Error", .red)
        default: (status, .gray)
        }
        Text(label).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.2), in: Capsule())
    }
}

struct RecordBar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        HStack(spacing: 12) {
            if recorder.isRecording, let start = recorder.startedAt {
                Image(systemName: "record.circle.fill").foregroundStyle(.red).symbolEffect(.pulse)
                TimelineView(.periodic(from: start, by: 1)) { ctx in
                    Text(Transcriber.timestamp(ctx.date.timeIntervalSince(start)))
                        .monospacedDigit().font(.title3)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Recording you + other speakers").foregroundStyle(.secondary)
                    Text(safetyNote).font(.caption)
                        .foregroundStyle(model.silentFor >= 60 ? .orange : .secondary)
                }
                Spacer()
                Button {
                    Task { await model.stopRecording() }
                } label: {
                    Label("Stop & Summarize", systemImage: "stop.fill")
                }
                .keyboardShortcut(".", modifiers: .command)
                .buttonStyle(.borderedProminent).tint(.red)
            } else {
                TextField("Meeting title (optional)", text: $model.newTitle)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                Picker("Capture", selection: $model.selectedSource) {
                    ForEach(model.sources) { s in Text(s.name).tag(s.id) }
                }
                .frame(maxWidth: 280)
                Button { Task { await model.refreshSources() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh app list")
                Spacer()
                Button {
                    Task { await model.startRecording() }
                } label: {
                    Label("Record", systemImage: "record.circle")
                }
                .keyboardShortcut("r", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(model.busy != nil)
            }
        }
        .padding(12)
    }

    private var safetyNote: String {
        let limit = model.autoStopSilenceMinutes
        if limit > 0, model.silentFor >= 60 {
            let left = max(0, Int((Double(limit * 60) - model.silentFor) / 60) + 1)
            return "No sound for \(Int(model.silentFor / 60)) min · stops in about \(left) min"
        }
        var note = "Saved every minute"
        if limit > 0 { note += " · stops after \(limit) min of silence" }
        if recorder.restarts > 0 { note += " · reconnected \(recorder.restarts)×" }
        return note
    }
}

struct MeetingDetail: View {
    @EnvironmentObject var model: AppModel
    let meeting: Meeting
    @State private var tab = 0
    @State private var jump: PlaybackJump?

    var body: some View {
        let summary = (try? String(contentsOf: meeting.summaryURL, encoding: .utf8))
        let transcript = (try? String(contentsOf: meeting.transcriptURL, encoding: .utf8))

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(meeting.title).font(.title2.bold())
                Spacer()
                Picker("", selection: $tab) {
                    Text("Summary").tag(0)
                    Text("Transcript").tag(1)
                }
                .pickerStyle(.segmented).frame(width: 200)
                Menu {
                    Button("Re-transcribe") { Task { await model.transcribe(meeting) } }
                    Button("Re-summarize") { Task { await model.summarize(meeting) } }
                        .disabled(transcript == nil)
                    Divider()
                    Button("Copy summary") { copy(summary) }.disabled(summary == nil)
                    Button("Copy transcript") { copy(transcript) }.disabled(transcript == nil)
                    Button("Show in Finder") { model.reveal(meeting) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).frame(width: 40)
                .disabled(model.busy != nil)
            }
            PlayerBar(meeting: meeting, jump: jump).id(meeting.id)
            ScrollView {
                Group {
                    if tab == 0 {
                        if let summary { MarkdownText(summary) }
                        else { Text(transcript == nil ? "Not transcribed yet." : "No summary yet. Use ⋯ → Re-summarize.").foregroundStyle(.secondary) }
                    } else {
                        TranscriptText(text: transcript ?? "Not transcribed yet.")
                            .environment(\.openURL, OpenURLAction { url in
                                guard let time = TranscriptText.time(from: url) else { return .systemAction }
                                jump = PlaybackJump(time: time)
                                return .handled
                            })
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            .id(meeting.id + meeting.status) // not on the player: it keeps playing while a summary finishes
        }
        .padding(16)
    }

    private func copy(_ s: String?) {
        guard let s else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

/// The transcript, with each line's time as a link that plays the audio from there.
/// One `Text`, so it can still be selected and copied across lines.
struct TranscriptText: View {
    let text: String

    var body: some View {
        Text(Self.linked(text)).font(.body.monospaced())
    }

    static func linked(_ text: String) -> AttributedString {
        var result = AttributedString()
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { result += AttributedString("\n") }
            guard let match = line.prefixMatch(of: #/\[(\d+):(\d\d):(\d\d)\]/#),
                  let h = Int(match.1), let m = Int(match.2), let s = Int(match.3) else {
                result += AttributedString(line)
                continue
            }
            var stamp = AttributedString(match.0)
            stamp.link = URL(string: "meetingscribe-time:\(h * 3600 + m * 60 + s)")
            result += stamp
            result += AttributedString(line[match.range.upperBound...])
        }
        return result
    }

    static func time(from url: URL) -> Double? {
        guard url.scheme == "meetingscribe-time" else { return nil }
        return Double(url.absoluteString.dropFirst("meetingscribe-time:".count))
    }
}

/// Lightweight Markdown renderer: headings + inline markdown per line.
struct MarkdownText: View {
    let lines: [String]
    init(_ text: String) { lines = text.components(separatedBy: "\n") }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("### ") {
                    inline(String(trimmed.dropFirst(4))).font(.headline).padding(.top, 4)
                } else if trimmed.hasPrefix("## ") {
                    inline(String(trimmed.dropFirst(3))).font(.title3.bold()).padding(.top, 8)
                } else if trimmed.hasPrefix("# ") {
                    inline(String(trimmed.dropFirst(2))).font(.title2.bold()).padding(.top, 8)
                } else if trimmed.hasPrefix("- [ ] ") {
                    HStack(alignment: .top) { Image(systemName: "square"); inline(String(trimmed.dropFirst(6))) }
                } else if trimmed.hasPrefix("- [x] ") {
                    HStack(alignment: .top) { Image(systemName: "checkmark.square"); inline(String(trimmed.dropFirst(6))) }
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .top) { Text("•"); inline(String(trimmed.dropFirst(2))) }
                        .padding(.leading, CGFloat(line.prefix { $0 == " " }.count) * 6)
                } else if !trimmed.isEmpty {
                    inline(trimmed)
                }
            }
        }
    }

    private func inline(_ s: String) -> Text {
        if let a = try? AttributedString(markdown: s) { return Text(a) }
        return Text(s)
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var apiKey = Keychain.load() ?? ""
    @State private var saved = false
    @State private var locales: [Locale] = []

    var body: some View {
        Form {
            Section("Summaries") {
                Picker("Summarize with", selection: $model.summaryEngine) {
                    ForEach(SummaryEngine.allCases) { e in Text(e.label).tag(e.rawValue) }
                }
                if model.summaryEngine == SummaryEngine.apple.rawValue {
                    if let reason = LocalSummarizer.unavailableReason {
                        Text(reason).font(.caption).foregroundStyle(.orange)
                    } else {
                        Text("Runs entirely on this Mac. No cost, nothing leaves your computer. Less detailed than Claude on long meetings.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Safety") {
                Picker("Auto-stop after silence", selection: $model.autoStopSilenceMinutes) {
                    Text("Never").tag(0)
                    ForEach([2, 5, 10, 15, 30], id: \.self) { Text("\($0) min").tag($0) }
                }
                Picker("Maximum recording length", selection: $model.maxRecordingHours) {
                    Text("No limit").tag(0)
                    ForEach([1, 2, 3, 4, 6, 8], id: \.self) { Text("\($0) h").tag($0) }
                }
                Text("Audio is saved every minute. Recording also stops and saves when the Mac goes to sleep or the app quits. Interrupted recordings are recovered on next launch.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Claude (optional)") {
                SecureField("Anthropic API key", text: $apiKey)
                HStack {
                    Button("Save key") { Keychain.save(apiKey); saved = true }
                    if saved { Text("Saved to Keychain").foregroundStyle(.secondary) }
                }
                Text("Model: \(Summarizer.model). Get a key at console.anthropic.com.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Transcription (on-device)") {
                Picker("Meeting language", selection: $model.localeID) {
                    ForEach(locales, id: \.identifier) { l in
                        Text(Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier)
                            .tag(l.identifier)
                    }
                    if !locales.contains(where: { $0.identifier == model.localeID }) {
                        Text(model.localeID).tag(model.localeID)
                    }
                }
                Text("The language model downloads automatically the first time.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Storage") {
                Button("Open recordings folder") { NSWorkspace.shared.open(Meeting.root) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .task { locales = await Transcriber.supportedLocales() }
    }
}

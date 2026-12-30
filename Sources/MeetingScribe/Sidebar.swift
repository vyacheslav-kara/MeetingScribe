import SwiftUI

/// Past meetings by month, with the recording controls always in reach at the bottom.
struct Sidebar: View {
    @EnvironmentObject var model: AppModel

    private var months: [(name: String, meetings: [Meeting])] {
        Dictionary(grouping: model.meetings) { Calendar.current.dateInterval(of: .month, for: $0.date)?.start ?? $0.date }
            .sorted { $0.key > $1.key }
            .map { ($0.key.formatted(.dateTime.month(.wide).year()), $0.value) }
    }

    var body: some View {
        List(selection: $model.selection) {
            ForEach(months, id: \.name) { month in
                Section(month.name) {
                    ForEach(month.meetings) { m in
                        MeetingRow(meeting: m)
                            .tag(m.id)
                            .contextMenu {
                                Button("Show in Finder") { model.reveal(m) }
                                Button("Move to Trash", role: .destructive) { model.delete(m) }
                            }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { RecordPanel() }
    }
}

struct MeetingRow: View {
    let meeting: Meeting

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(meeting.hasDefaultTitle ? meeting.date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)) : meeting.title)
                .font(.body.weight(.medium)).lineLimit(1)
            HStack(spacing: 5) {
                if meeting.status == "recording" {
                    Circle().fill(Theme.record).frame(width: 7, height: 7)
                    Text("Recording now")
                } else {
                    Text(subtitle).lineLimit(1)
                    // Only unfinished meetings carry a mark; a summary is the normal case.
                    if let (label, color) = mark {
                        Spacer(minLength: 4)
                        Text(label).foregroundStyle(color)
                    }
                }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var subtitle: String {
        let time = meeting.date.formatted(date: .omitted, time: .shortened)
        let day = meeting.hasDefaultTitle ? "" : meeting.date.formatted(.dateTime.day().month(.abbreviated)) + ", "
        return "\(day)\(time) · \(meeting.length)"
    }

    private var mark: (String, Color)? {
        switch meeting.status {
        case "error": ("Failed", Theme.record)
        case "recorded" where !FileManager.default.fileExists(atPath: meeting.transcriptURL.path): ("Audio only", .orange)
        case "transcribed": ("No summary", .orange)
        default: nil
        }
    }
}

struct RecordPanel: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let busy = model.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if recorder.isRecording, let start = recorder.startedAt {
                HStack(spacing: 8) {
                    Circle().fill(Theme.record).frame(width: 9, height: 9)
                    ElapsedTime(start: start).font(.title3.weight(.semibold))
                }
                Button { Task { await model.stopRecording() } } label: { Label("Stop & Summarize", systemImage: "stop.fill") }
                    .buttonStyle(RecordButtonStyle())
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop and summarize (⌘.)")
            } else {
                TextField("Meeting title (optional)", text: $model.newTitle).textFieldStyle(.roundedBorder)
                Picker("Capture", selection: $model.selectedSource) {
                    ForEach(model.sources) { s in Text(s.bundleID == nil ? "All system audio" : s.name).tag(s.id) }
                }
                .labelsHidden()
                .help("Which app's sound to record. All system audio is the safest choice for Teams.")
                // Keeps the app list current, so it needs no refresh button.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    Task { await model.refreshSources() }
                }
                Button { Task { await model.startRecording() } } label: { Label("Record", systemImage: "circle.fill") }
                    .buttonStyle(RecordButtonStyle())
                    .keyboardShortcut("r", modifiers: .command)
                    .help("Start recording (⌘R)")
                    .disabled(model.busy != nil)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

struct ElapsedTime: View {
    let start: Date
    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { ctx in
            Text(Transcriber.timestamp(max(0, ctx.date.timeIntervalSince(start)))).monospacedDigit()
        }
    }
}

import AppKit
import SwiftUI

struct MeetingDetail: View {
    @EnvironmentObject var model: AppModel
    let meeting: Meeting
    @AppStorage("detailTab") private var tab = 0
    @State private var jump: PlaybackJump?

    var body: some View {
        let summary = try? String(contentsOf: meeting.summaryURL, encoding: .utf8)
        let transcript = try? String(contentsOf: meeting.transcriptURL, encoding: .utf8)

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.headline).font(.system(size: 30, weight: .bold)).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Text(subtitle).font(.title3).foregroundStyle(.white.opacity(0.75))
                }
                PlayerBar(meeting: meeting, jump: jump).id(meeting.id)
            }
            .padding(.horizontal, Theme.gutter).padding(.top, 4).padding(.bottom, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(.white)
            .background(Theme.band.ignoresSafeArea())
            .environment(\.colorScheme, .dark)

            HStack(spacing: 14) {
                Picker("Show", selection: $tab) {
                    Text("Summary").tag(0)
                    Text("Transcript").tag(1)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                CopyButton(text: tab == 0 ? summary : transcript).id("\(meeting.id)\(tab)")
                Menu {
                    Button("Transcribe Again") { Task { await model.transcribe(meeting) } }.disabled(model.busy != nil)
                    Button("Summarize Again") { Task { await model.summarize(meeting) } }
                        .disabled(transcript == nil || model.busy != nil)
                    Divider()
                    Button("Show in Finder") { model.reveal(meeting) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More actions").accessibilityLabel("More actions")
            }
            .controlSize(.large)
            .padding(.horizontal, Theme.gutter).padding(.vertical, 12)

            Group {
                if tab == 0 {
                    if let summary {
                        SummaryView(text: summary)
                    } else if transcript != nil {
                        empty("No summary yet", "text.badge.plus", "Summarize") { await model.summarize(meeting) }
                    } else {
                        notTranscribed
                    }
                } else if let transcript {
                    TranscriptView(text: transcript) { jump = PlaybackJump(time: $0) }
                } else {
                    notTranscribed
                }
            }
            .id(meeting.id + meeting.status) // not on the player: it keeps playing while a summary finishes
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var subtitle: String {
        let day = meeting.hasDefaultTitle ? "" : meeting.date.formatted(.dateTime.weekday(.wide).day().month(.wide)) + ", "
        return "\(day)\(meeting.date.formatted(date: .omitted, time: .shortened)) · \(meeting.length)"
    }

    private var notTranscribed: some View {
        empty("Not transcribed yet", "waveform", "Transcribe") { await model.process(meeting) }
    }

    private func empty(_ title: String, _ icon: String, _ action: String,
                       run: @escaping () async -> Void) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } actions: {
            Button(action) { Task { await run() } }.disabled(model.busy != nil)
        }
    }
}

struct CopyButton: View {
    let text: String?
    @State private var copied = false

    var body: some View {
        Button {
            guard let text else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderless)
        .disabled(text == nil)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}

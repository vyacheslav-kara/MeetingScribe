import AppKit
import Foundation
import SwiftUI

struct Meeting: Codable, Identifiable, Hashable {
    var id: String          // folder name
    var title: String
    var date: Date
    var duration: Double
    var systemOffset: Double
    var micOffset: Double
    var locale: String
    var status: String      // recorded | transcribed | summarized | error

    static let root: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("MeetingScribe", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    var folder: URL { Meeting.root.appendingPathComponent(id, isDirectory: true) }
    var transcriptURL: URL { folder.appendingPathComponent("transcript.md") }
    var summaryURL: URL { folder.appendingPathComponent("summary.md") }
    var metaURL: URL { folder.appendingPathComponent("meeting.json") }

    func save() throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = .prettyPrinted
        try enc.encode(self).write(to: metaURL)
    }
}

enum SummaryEngine: String, CaseIterable, Identifiable {
    case apple, claude
    var id: String { rawValue }
    var label: String {
        switch self {
        case .apple: "Apple Intelligence — free, on-device"
        case .claude: "Claude — best quality, needs API key"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var meetings: [Meeting] = []
    @Published var selection: Meeting.ID?
    @Published var sources: [AudioSource] = [AudioSource(name: "All system audio (recommended)", bundleID: nil)]
    @Published var selectedSource: AudioSource.ID = "__all__"
    @Published var newTitle = ""
    @Published var busy: String?          // progress text while processing
    @Published var errorMessage: String?
    @AppStorage("localeID") var localeID: String = Locale.current.identifier
    @AppStorage("summaryEngine") var summaryEngine: String = SummaryEngine.apple.rawValue

    let recorder = Recorder()
    private var currentMeeting: Meeting?

    init() {
        loadMeetings()
        Task { await refreshSources() }
    }

    func refreshSources() async {
        sources = await Recorder.availableSources()
        // Auto-pick Microsoft Teams if running? Keep "all audio" default: Teams plays audio
        // through helper processes that a per-app filter can miss.
        if !sources.contains(where: { $0.id == selectedSource }) { selectedSource = "__all__" }
    }

    func loadMeetings() {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let dirs = (try? FileManager.default.contentsOfDirectory(at: Meeting.root, includingPropertiesForKeys: nil)) ?? []
        meetings = dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("meeting.json")) else { return nil }
            return try? dec.decode(Meeting.self, from: data)
        }.sorted { $0.date > $1.date }
    }

    // MARK: Recording

    func startRecording() async {
        errorMessage = nil
        let date = Date()
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let id = fmt.string(from: date)
        let title = newTitle.trimmingCharacters(in: .whitespaces).isEmpty
            ? "Meeting \(date.formatted(date: .abbreviated, time: .shortened))"
            : newTitle.trimmingCharacters(in: .whitespaces)
        let meeting = Meeting(id: id, title: title, date: date, duration: 0, systemOffset: 0,
                              micOffset: 0, locale: localeID, status: "recording")
        do {
            try FileManager.default.createDirectory(at: meeting.folder, withIntermediateDirectories: true)
            let source = sources.first { $0.id == selectedSource } ?? sources[0]
            try await recorder.start(source: source, folder: meeting.folder)
            currentMeeting = meeting
        } catch {
            try? FileManager.default.removeItem(at: meeting.folder)
            errorMessage = "Could not start recording: \(error.localizedDescription)\n\nCheck System Settings → Privacy & Security → Screen & System Audio Recording and Microphone."
        }
    }

    func stopRecording() async {
        guard var meeting = currentMeeting else { return }
        currentMeeting = nil
        do {
            let result = try await recorder.stop()
            meeting.duration = result.duration
            meeting.systemOffset = result.systemOffset
            meeting.micOffset = result.micOffset
            meeting.status = "recorded"
            try meeting.save()
            newTitle = ""
            loadMeetings()
            selection = meeting.id
            await process(meeting)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Processing

    func process(_ meeting: Meeting) async {
        await transcribe(meeting)
        if let updated = meetings.first(where: { $0.id == meeting.id }), updated.status == "transcribed" {
            await summarize(updated)
        }
    }

    func transcribe(_ meeting: Meeting) async {
        var meeting = meeting
        errorMessage = nil
        busy = "Transcribing your voice…"
        defer { busy = nil }
        do {
            let locale = Locale(identifier: meeting.locale)
            let mine = try await Transcriber.transcribe(
                url: meeting.folder.appendingPathComponent("me.m4a"),
                locale: locale, speaker: "Me", offset: meeting.micOffset)
            busy = "Transcribing other speakers…"
            let others = try await Transcriber.transcribe(
                url: meeting.folder.appendingPathComponent("others.m4a"),
                locale: locale, speaker: "Others", offset: meeting.systemOffset)
            let text = Transcriber.render(Transcriber.merge([mine, others]))
            try (text.isEmpty ? "(No speech detected.)" : text).write(to: meeting.transcriptURL, atomically: true, encoding: .utf8)
            meeting.status = "transcribed"
            try meeting.save()
        } catch {
            meeting.status = "error"
            try? meeting.save()
            errorMessage = "Transcription failed: \(error.localizedDescription)"
        }
        loadMeetings()
    }

    func summarize(_ meeting: Meeting) async {
        var meeting = meeting
        errorMessage = nil
        guard let transcript = try? String(contentsOf: meeting.transcriptURL, encoding: .utf8) else {
            errorMessage = "No transcript yet."
            return
        }
        defer { busy = nil }
        do {
            let summary: String
            if summaryEngine == SummaryEngine.claude.rawValue {
                guard let key = Keychain.load(), !key.isEmpty else {
                    errorMessage = "Add your Anthropic API key in Settings (⌘,), or switch to the free Apple Intelligence summarizer."
                    return
                }
                busy = "Asking Claude for a summary…"
                summary = try await Summarizer.summarize(transcript: transcript, title: meeting.title, apiKey: key)
            } else {
                busy = "Summarizing on-device…"
                summary = try await LocalSummarizer.summarize(transcript: transcript, title: meeting.title) { [weak self] text in
                    self?.busy = text
                }
            }
            try summary.write(to: meeting.summaryURL, atomically: true, encoding: .utf8)
            meeting.status = "summarized"
            try meeting.save()
        } catch {
            errorMessage = "Summary failed: \(error.localizedDescription)"
        }
        loadMeetings()
    }

    func delete(_ meeting: Meeting) {
        try? FileManager.default.trashItem(at: meeting.folder, resultingItemURL: nil)
        if selection == meeting.id { selection = nil }
        loadMeetings()
    }

    func reveal(_ meeting: Meeting) {
        NSWorkspace.shared.activateFileViewerSelecting([meeting.folder])
    }
}

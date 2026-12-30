import AppKit
import Foundation
import SwiftUI
import UserNotifications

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
    /// The microphone track with the speakers' sound removed. Only exists if the mic picked it up.
    var cleanMicURL: URL { folder.appendingPathComponent("me_clean.m4a") }
    /// The best available microphone track.
    var micURL: URL {
        FileManager.default.fileExists(atPath: cleanMicURL.path) ? cleanMicURL : folder.appendingPathComponent("me.m4a")
    }
    var systemURL: URL { folder.appendingPathComponent("others.m4a") }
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
        case .apple: "Apple Intelligence (free)"
        case .claude: "Claude (needs API key)"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var meetings: [Meeting] = []
    @Published var selection: Meeting.ID?
    @Published var sources: [AudioSource] = [AudioSource(name: "All system audio (recommended)", bundleID: nil)]
    @Published var selectedSource: AudioSource.ID = "__all__"
    @Published var newTitle = ""
    @Published var busy: String?          // progress text while processing
    @Published var errorMessage: String?
    @AppStorage("localeID") var localeID: String = Locale.current.identifier
    @AppStorage("summaryEngine") var summaryEngine: String = SummaryEngine.apple.rawValue
    /// Stop automatically after this many minutes with no sound on either track (0 = never).
    @AppStorage("autoStopSilenceMinutes") var autoStopSilenceMinutes: Int = 5
    /// Stop automatically after this many hours (0 = never).
    @AppStorage("maxRecordingHours") var maxRecordingHours: Int = 4
    /// Seconds with no sound on either track, while recording.
    @Published var silentFor: Double = 0

    let recorder = Recorder()
    private var currentMeeting: Meeting?
    private var watchdog: Task<Void, Never>?
    private var queue: [Meeting] = []   // meetings waiting to be processed
    private var processing = false

    private init() {
        loadMeetings()
        selection = meetings.first?.id
        Task { await refreshSources() }
        // Sleep kills audio capture: save the recording first.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSleep() }
        }
        recoverInterrupted()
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
        if let free = SegmentStore.freeSpace(at: Meeting.root), free < 500_000_000 {
            errorMessage = "Not enough disk space to record (less than 500 MB free)."
            return
        }
        do {
            try FileManager.default.createDirectory(at: meeting.folder, withIntermediateDirectories: true)
            // Saved now with status "recording": if the app crashes or the Mac shuts down,
            // the next launch finds it and recovers the saved segments.
            try meeting.save()
            let source = sources.first { $0.id == selectedSource } ?? sources[0]
            try await recorder.start(source: source, folder: meeting.folder)
            currentMeeting = meeting
            loadMeetings()
            selection = meeting.id
            startWatchdog()
            Notifier.requestPermission()
        } catch {
            try? FileManager.default.removeItem(at: meeting.folder)
            errorMessage = "Could not start recording: \(error.localizedDescription)\n\nCheck System Settings → Privacy & Security → Screen & System Audio Recording and Microphone."
        }
    }

    /// Stops recording, saves it, then transcribes and summarizes.
    /// `reason` is set when the app stopped on its own (silence, sleep, time limit, error).
    func stopRecording(reason: String? = nil) async {
        guard let meeting = currentMeeting else { return }
        currentMeeting = nil
        watchdog?.cancel()
        watchdog = nil
        silentFor = 0
        let duration = await recorder.stop()
        newTitle = ""
        if let reason {
            Notifier.post(title: "Recording saved", body: "\(meeting.title): \(reason)")
        }
        var m = meeting
        m.duration = duration
        try? m.save()
        selection = m.id
        enqueue(m)
    }

    /// Stop without processing (used when quitting). The next launch recovers and processes it.
    func stopForQuit() async {
        guard currentMeeting != nil else { return }
        watchdog?.cancel()
        await recorder.stop()
        currentMeeting = nil
    }

    var isRecording: Bool { currentMeeting != nil }

    private func handleSleep() {
        guard currentMeeting != nil else { return }
        // Close the open segments synchronously, before the Mac actually sleeps.
        recorder.finalizeSegments()
        Task { await stopRecording(reason: "stopped because the Mac went to sleep.") }
    }

    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, let started = self.recorder.startedAt, self.currentMeeting != nil else { return }
                self.silentFor = self.recorder.secondsSinceSound()
                let elapsed = Date().timeIntervalSince(started)

                if let failure = self.recorder.failure {
                    await self.stopRecording(reason: failure)
                } else if self.autoStopSilenceMinutes > 0, self.silentFor >= Double(self.autoStopSilenceMinutes * 60) {
                    await self.stopRecording(reason: "stopped after \(self.autoStopSilenceMinutes) min of silence.")
                } else if self.maxRecordingHours > 0, elapsed >= Double(self.maxRecordingHours * 3600) {
                    await self.stopRecording(reason: "stopped at the \(self.maxRecordingHours) h limit.")
                } else if let free = SegmentStore.freeSpace(at: Meeting.root), free < 200_000_000 {
                    await self.stopRecording(reason: "stopped because the disk is almost full.")
                }
            }
        }
    }

    // MARK: Recovery

    /// Meetings still marked "recording" were cut off by a crash, force quit or shutdown.
    /// Their finished 1-minute segments are on disk: join them and process as usual.
    private func recoverInterrupted() {
        let interrupted = meetings.filter { $0.status == "recording" }
        guard !interrupted.isEmpty else { return }
        Notifier.post(title: "Recovered recordings",
                      body: "\(interrupted.count) interrupted recording(s) were saved and are being processed.")
        for m in interrupted.reversed() { enqueue(m) }
    }

    // MARK: Processing

    /// Process meetings one at a time, in the order they were queued.
    private func enqueue(_ meeting: Meeting) {
        queue.append(meeting)
        guard !processing else { return }
        processing = true
        Task {
            while !queue.isEmpty {
                let next = queue.removeFirst()
                await finishRecording(next)
            }
            processing = false
        }
    }

    /// Joins segments into me.m4a / others.m4a, then transcribes and summarizes.
    private func finishRecording(_ meeting: Meeting) async {
        var meeting = meeting
        if SegmentStore.hasSegments(meeting.folder) {
            busy = "Saving recording…"
            let folder = meeting.folder
            let result = await Task.detached { () -> (me: (offset: Double, duration: Double)?, others: (offset: Double, duration: Double)?, error: Error?) in
                do {
                    let me = try SegmentStore.merge(meetingFolder: folder, prefix: "me",
                                                    into: folder.appendingPathComponent("me.m4a"))
                    let others = try SegmentStore.merge(meetingFolder: folder, prefix: "others",
                                                        into: folder.appendingPathComponent("others.m4a"))
                    return (me, others, nil)
                } catch {
                    return (nil, nil, error)
                }
            }.value
            busy = nil
            if let error = result.error {
                meeting.status = "error"
                try? meeting.save()
                errorMessage = "Couldn't save the recording: \(error.localizedDescription). The 1-minute parts are kept in the meeting folder."
                loadMeetings()
                return
            }
            if result.me == nil && result.others == nil {
                meeting.status = "error"
                try? meeting.save()
                errorMessage = "\(meeting.title): no audio was recorded."
                loadMeetings()
                return
            }
            meeting.micOffset = result.me?.offset ?? 0
            meeting.systemOffset = result.others?.offset ?? 0
            let end = max((result.me?.offset ?? 0) + (result.me?.duration ?? 0),
                          (result.others?.offset ?? 0) + (result.others?.duration ?? 0))
            if meeting.duration <= 0 { meeting.duration = end }
            // Both tracks are joined and readable: the parts are no longer needed.
            try? FileManager.default.removeItem(at: SegmentStore.segmentsFolder(meeting.folder))
        }
        meeting.status = "recorded"
        try? meeting.save()
        loadMeetings()
        await process(meeting)
    }

    func process(_ meeting: Meeting) async {
        await transcribe(meeting)
        if let updated = meetings.first(where: { $0.id == meeting.id }), updated.status == "transcribed" {
            await summarize(updated)
        }
    }

    func transcribe(_ meeting: Meeting) async {
        var meeting = meeting
        errorMessage = nil
        busy = "Removing speaker sound from your mic…"
        defer { busy = nil }
        await removeEcho(meeting)
        busy = "Transcribing your voice…"
        do {
            let locale = Locale(identifier: meeting.locale)
            let mine = try await Transcriber.transcribe(
                url: meeting.micURL,
                locale: locale, speaker: "Me", offset: meeting.micOffset)
            busy = "Transcribing other speakers…"
            let others = try await Transcriber.transcribe(
                url: meeting.systemURL,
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

    /// Without headphones the mic also records everyone else, and their words would appear twice.
    /// me.m4a is never changed. If cleaning isn't needed or fails, it's used as it is.
    private func removeEcho(_ meeting: Meeting) async {
        await Task.detached(priority: .userInitiated) {
            let report = try? EchoRemover.clean(
                mic: meeting.folder.appendingPathComponent("me.m4a"), micOffset: meeting.micOffset,
                reference: meeting.systemURL, referenceOffset: meeting.systemOffset, to: meeting.cleanMicURL)
            if report == nil { try? FileManager.default.removeItem(at: meeting.cleanMicURL) }
        }.value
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
        guard meeting.id != currentMeeting?.id else { return }
        try? FileManager.default.trashItem(at: meeting.folder, resultingItemURL: nil)
        if selection == meeting.id { selection = nil }
        loadMeetings()
    }

    func reveal(_ meeting: Meeting) {
        NSWorkspace.shared.activateFileViewerSelecting([meeting.folder])
    }
}

/// Local notifications for things that happen while the user isn't looking.
enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

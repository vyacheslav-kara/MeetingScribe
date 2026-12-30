import AVFoundation
import CoreMedia
import Speech

struct Segment: Codable, Hashable {
    var speaker: String
    var start: Double
    var end: Double
    var text: String
}

/// On-device transcription with Apple's SpeechAnalyzer (macOS 26+). Audio never leaves the Mac.
enum Transcriber {
    static func supportedLocales() async -> [Locale] {
        await SpeechTranscriber.supportedLocales
            .sorted { $0.identifier < $1.identifier }
    }

    static func transcribe(url: URL, locale: Locale, speaker: String, offset: Double) async throws -> [Segment] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AppError("Language \(locale.identifier) is not supported for on-device transcription.")
        }

        let transcriber = SpeechTranscriber(
            locale: supported,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )

        // Download the language model the first time it's used.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: url)

        let collector = Task { () throws -> [Segment] in
            var segments: [Segment] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let start = CMTimeGetSeconds(result.range.start)
                let end = CMTimeGetSeconds(result.range.end)
                segments.append(Segment(
                    speaker: speaker,
                    start: (start.isFinite ? start : 0) + offset,
                    end: (end.isFinite ? end : 0) + offset,
                    text: text
                ))
            }
            return segments
        }

        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await collector.value
    }

    /// Interleave both tracks by time and merge consecutive lines from the same speaker.
    static func merge(_ tracks: [[Segment]]) -> [Segment] {
        let sorted = tracks.flatMap { $0 }.sorted { $0.start < $1.start }
        var merged: [Segment] = []
        for seg in sorted {
            if var last = merged.last, last.speaker == seg.speaker, seg.start - last.end < 2.0,
               seg.start - last.start < 20 { // start a new line now and then, so there's a time to click
                last.text += " " + seg.text
                last.end = max(last.end, seg.end)
                merged[merged.count - 1] = last
            } else {
                merged.append(seg)
            }
        }
        return merged
    }

    static func render(_ segments: [Segment]) -> String {
        segments.map { "[\(timestamp($0.start))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
    }

    static func timestamp(_ t: Double) -> String {
        let s = Int(t.rounded(.down))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }
}

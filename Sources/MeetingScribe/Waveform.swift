import AVFoundation
import SwiftUI

/// Volume over time for a meeting, as `bucketCount` loudness values per track.
/// Reading hours of audio takes a few seconds, so the result is cached in the meeting folder.
enum Waveform {
    static let bucketCount = 1000

    struct Levels: Codable, Equatable {
        var me: [Float]
        var others: [Float]

        /// Bar heights from 0 to 1 for the chosen channel.
        func bars(for channel: Channel) -> [Float] {
            switch channel {
            case .me: normalize(me)
            case .others: normalize(others)
            case .both: normalize(zip(me, others).map { max($0, $1) })
            }
        }
    }

    static func load(for meeting: Meeting, duration: Double) async -> Levels? {
        let cache = meeting.folder.appendingPathComponent("waveform.json")
        let me = meeting.folder.appendingPathComponent("me.m4a")
        let others = meeting.folder.appendingPathComponent("others.m4a")
        if let cached = readCache(cache, newerThan: [me, others]) { return cached }

        async let meLevels = rms(url: me, offset: meeting.micOffset, duration: duration)
        async let othersLevels = rms(url: others, offset: meeting.systemOffset, duration: duration)
        let levels = await Levels(me: meLevels, others: othersLevels)
        guard !Task.isCancelled else { return nil }
        if let data = try? JSONEncoder().encode(levels) { try? data.write(to: cache, options: .atomic) }
        return levels
    }

    private static func readCache(_ cache: URL, newerThan sources: [URL]) -> Levels? {
        func modified(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        guard let made = modified(cache), sources.allSatisfy({ (modified($0) ?? .distantPast) <= made }),
              let data = try? Data(contentsOf: cache),
              let levels = try? JSONDecoder().decode(Levels.self, from: data),
              levels.me.count == bucketCount, levels.others.count == bucketCount
        else { return nil }
        return levels
    }

    /// Average loudness of one track in each slice of the meeting's timeline.
    private static func rms(url: URL, offset: Double, duration: Double) async -> [Float] {
        var sums = [Float](repeating: 0, count: bucketCount)
        var counts = [Float](repeating: 0, count: bucketCount)
        guard duration > 0, let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return sums }
        let rate = file.processingFormat.sampleRate
        let block = 1024
        while file.framePosition < file.length, !Task.isCancelled {
            let start = file.framePosition
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0,
                  let samples = buffer.floatChannelData?[0] else { break }
            let n = Int(buffer.frameLength)
            for b in stride(from: 0, to: n, by: block) {
                let seconds = offset + Double(start + AVAudioFramePosition(b)) / rate
                let bucket = min(bucketCount - 1, max(0, Int(seconds / duration * Double(bucketCount))))
                var sum: Float = 0
                for i in stride(from: b, to: min(b + block, n), by: 4) { sum += samples[i] * samples[i] }
                sums[bucket] += sum
                counts[bucket] += Float((min(b + block, n) - b + 3) / 4)
            }
        }
        return zip(sums, counts).map { $1 > 0 ? ($0 / $1).squareRoot() : 0 }
    }

    /// Scale so normal speech fills the height; one loud bang shouldn't flatten everything else.
    static func normalize(_ levels: [Float]) -> [Float] {
        let reference = levels.sorted()[levels.count * 98 / 100]
        guard reference > 0.0005 else { return levels.map { _ in 0 } } // effectively silent
        return levels.map { min(1, $0 / reference) }
    }
}

/// Bars showing volume; the played part is highlighted. Click or drag to move.
struct WaveformView: View {
    let levels: [Float]
    let progress: Double // 0...1
    /// Called with a position 0...1; `done` is true when the click or drag ends.
    let onScrub: (_ position: Double, _ done: Bool) -> Void

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let step: CGFloat = 3
                let bars = max(1, Int(size.width / step))
                for i in 0..<bars {
                    var level: Float = 0
                    if !levels.isEmpty {
                        let from = i * levels.count / bars
                        let to = min(levels.count, max(from + 1, (i + 1) * levels.count / bars))
                        level = levels[from..<to].reduce(0, +) / Float(to - from)
                    }
                    let height = max(2, CGFloat(level) * size.height)
                    let rect = CGRect(x: CGFloat(i) * step, y: (size.height - height) / 2, width: 2, height: height)
                    let played = (Double(i) + 0.5) / Double(bars) <= progress
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1),
                             with: played ? .color(.accentColor) : .color(.secondary.opacity(0.45)))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { onScrub(position($0.location.x, geo.size.width), false) }
                .onEnded { onScrub(position($0.location.x, geo.size.width), true) })
        }
        .accessibilityHidden(true) // the slider below does the same job
    }

    private func position(_ x: CGFloat, _ width: CGFloat) -> Double {
        width > 0 ? min(1, max(0, Double(x / width))) : 0
    }
}

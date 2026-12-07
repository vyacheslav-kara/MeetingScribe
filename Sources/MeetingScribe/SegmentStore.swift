import AVFoundation
import Foundation

/// Reads the 1-minute segments a recording is saved as, and joins them into one file per track.
enum SegmentStore {
    struct Piece {
        let url: URL
        let offset: Double // seconds from the start of the recording
    }

    static func segmentsFolder(_ meetingFolder: URL) -> URL {
        meetingFolder.appendingPathComponent("segments", isDirectory: true)
    }

    static func hasSegments(_ meetingFolder: URL) -> Bool {
        FileManager.default.fileExists(atPath: segmentsFolder(meetingFolder).path)
    }

    /// Finished segments for one track (`me` or `others`), in time order.
    /// Segments still named `.partial` were never closed (crash) and can't be read.
    static func pieces(in meetingFolder: URL, prefix: String) -> [Piece] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: segmentsFolder(meetingFolder), includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url -> Piece? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "m4a", !name.hasSuffix(".partial"),
                  name.hasPrefix(prefix + "_"),
                  let ms = Int64(name.dropFirst(prefix.count + 1)) else { return nil }
            return Piece(url: url, offset: Double(ms) / 1000)
        }
        .sorted { $0.offset < $1.offset }
    }

    /// Joins a track's segments into `out`, filling any gaps with silence so timestamps stay right.
    /// Unreadable segments are skipped. Returns the first segment's offset and the total length,
    /// or nil if there was no readable audio.
    static func merge(meetingFolder: URL, prefix: String, into out: URL) throws -> (offset: Double, duration: Double)? {
        let pieces = pieces(in: meetingFolder, prefix: prefix)
        let tmp = out.deletingPathExtension().appendingPathExtension("merging.m4a")
        try? FileManager.default.removeItem(at: tmp)

        var writer: AVAudioFile?
        var outFormat: AVAudioFormat?
        var startOffset = 0.0
        var written: AVAudioFramePosition = 0

        for piece in pieces {
            guard let input = try? AVAudioFile(forReading: piece.url, commonFormat: .pcmFormatFloat32, interleaved: false),
                  input.length > 0 else {
                NSLog("Skipping unreadable segment \(piece.url.lastPathComponent)")
                continue
            }
            let inFormat = input.processingFormat

            if writer == nil {
                let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFormat.sampleRate,
                                           channels: inFormat.channelCount, interleaved: false)!
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                    AVEncoderBitRateKey: 64_000 * Int(format.channelCount),
                ]
                writer = try AVAudioFile(forWriting: tmp, settings: settings,
                                         commonFormat: .pcmFormatFloat32, interleaved: false)
                outFormat = format
                startOffset = piece.offset
            }
            guard let writer, let outFormat else { break }

            // Fill gaps (e.g. capture restarted after an audio device change) with silence.
            var gap = AVAudioFramePosition(((piece.offset - startOffset) * outFormat.sampleRate).rounded()) - written
            while gap > 0 {
                let n = AVAudioFrameCount(min(gap, 48_000))
                let silence = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: n)!
                silence.frameLength = n
                for c in 0..<Int(outFormat.channelCount) {
                    silence.floatChannelData![c].update(repeating: 0, count: Int(n))
                }
                try writer.write(from: silence)
                written += AVAudioFramePosition(n)
                gap -= AVAudioFramePosition(n)
            }

            let converter = inFormat == outFormat ? nil : AVAudioConverter(from: inFormat, to: outFormat)
            let chunk: AVAudioFrameCount = 32_768
            while input.framePosition < input.length {
                let buf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: chunk)!
                do { try input.read(into: buf, frameCount: chunk) } catch { break } // truncated segment
                if buf.frameLength == 0 { break }
                if let converter {
                    let cap = AVAudioFrameCount(Double(buf.frameLength) * outFormat.sampleRate / inFormat.sampleRate) + 1024
                    let converted = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap)!
                    var fed = false
                    var err: NSError?
                    converter.convert(to: converted, error: &err) { _, status in
                        if fed { status.pointee = .noDataNow; return nil }
                        fed = true
                        status.pointee = .haveData
                        return buf
                    }
                    if converted.frameLength > 0 {
                        try writer.write(from: converted)
                        written += AVAudioFramePosition(converted.frameLength)
                    }
                } else {
                    try writer.write(from: buf)
                    written += AVAudioFramePosition(buf.frameLength)
                }
            }
        }

        guard let writer, let outFormat else { return nil }
        writer.close()
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.moveItem(at: tmp, to: out)
        return (startOffset, Double(written) / outFormat.sampleRate)
    }

    /// Free space on the volume holding `url`, in bytes.
    static func freeSpace(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

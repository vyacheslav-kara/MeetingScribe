import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Writes one audio track (system audio or microphone) as a series of short AAC segments.
///
/// Each segment is closed (finalized) after `segmentLength` seconds and a new one is started,
/// so a crash, power loss or sleep loses at most the segment in progress. Segments are named
/// `<prefix>_<offset-ms>.m4a`, where the offset is measured from the start of the recording,
/// so the timeline can be rebuilt from the folder alone. A segment being written has a
/// `.partial.m4a` name until it is closed.
final class SegmentedTrackWriter {
    let folder: URL
    let prefix: String
    let hostStart: CMTime
    let segmentLength: Double

    private var file: AVAudioFile?
    private var fileFormat: AVAudioFormat?
    private var partialURL: URL?
    private var finalURL: URL?
    private var segmentStartPTS: CMTime?
    private(set) var error: Error?
    private(set) var segmentsWritten = 0
    /// Seconds since `hostStart` of the last buffer that wasn't silence.
    private(set) var lastSoundAt: Double = 0
    /// Loudest buffer since the level display last read it.
    var peakLevel: Float = 0

    init(folder: URL, prefix: String, hostStart: CMTime, segmentLength: Double) {
        self.folder = folder
        self.prefix = prefix
        self.hostStart = hostStart
        self.segmentLength = segmentLength
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid,
              let desc = sampleBuffer.formatDescription,
              var asbd = desc.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &asbd) else { return }
        let pts = sampleBuffer.presentationTimeStamp

        // Rotate when the segment is long enough, or if the input format changed (e.g. new mic).
        if let start = segmentStartPTS, CMTimeGetSeconds(CMTimeSubtract(pts, start)) >= segmentLength {
            close()
        }
        if let current = fileFormat, current != format {
            close()
        }

        if file == nil {
            let offset = max(0, CMTimeGetSeconds(CMTimeSubtract(pts, hostStart)))
            let base = String(format: "%@_%010lld", prefix, Int64((offset * 1000).rounded()))
            let final = folder.appendingPathComponent(base + ".m4a")
            let partial = folder.appendingPathComponent(base + ".partial.m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 64_000 * Int(format.channelCount),
            ]
            do {
                file = try AVAudioFile(forWriting: partial, settings: settings,
                                       commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                fileFormat = format
                partialURL = partial
                finalURL = final
                segmentStartPTS = pts
            } catch {
                self.error = error
                return
            }
        }

        do {
            try sampleBuffer.withAudioBufferList { abl, _ in
                guard let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: abl.unsafePointer) else { return }
                try file?.write(from: pcm)
                let level = Self.rms(pcm)
                peakLevel = max(peakLevel, level)
                if level > 0.01 { // about -40 dBFS
                    lastSoundAt = CMTimeGetSeconds(CMTimeSubtract(pts, hostStart))
                }
            }
        } catch {
            self.error = error
        }
    }

    /// Finalize the current segment so it's playable on disk. The next buffer starts a new one.
    func close() {
        guard let f = file else { return }
        f.close()
        file = nil
        fileFormat = nil
        segmentStartPTS = nil
        if let partialURL, let finalURL {
            try? FileManager.default.moveItem(at: partialURL, to: finalURL)
            segmentsWritten += 1
        }
        partialURL = nil
        finalURL = nil
    }

    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        let n = Int(buffer.frameLength)
        guard n > 0, let data = buffer.floatChannelData else { return 0 }
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        let ch = data[0]
        var sum: Float = 0
        var count = 0
        var i = 0
        while i < n { let v = ch[i * stride]; sum += v * v; count += 1; i += 4 }
        return count > 0 ? (sum / Float(count)).squareRoot() : 0
    }
}

/// Receives ScreenCaptureKit buffers. All callbacks arrive on one serial queue.
final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let system: SegmentedTrackWriter
    let mic: SegmentedTrackWriter
    var onStop: ((Error) -> Void)?

    init(system: SegmentedTrackWriter, mic: SegmentedTrackWriter) {
        self.system = system
        self.mic = mic
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio: system.append(sampleBuffer)
        case .microphone: mic.append(sampleBuffer)
        default: break // video frames ignored
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop?(error)
    }
}

struct AudioSource: Hashable, Identifiable {
    var id: String { bundleID ?? "__all__" }
    let name: String
    let bundleID: String? // nil = all system audio
}

@MainActor
final class Recorder: ObservableObject {
    static let segmentLength: Double = 60

    @Published private(set) var isRecording = false
    @Published private(set) var startedAt: Date?
    /// Set when capture died and couldn't be restarted. The app should stop and save.
    @Published private(set) var failure: String?
    @Published private(set) var restarts = 0

    private var stream: SCStream?
    private var output: CaptureOutput?
    private var source: AudioSource?
    private var micDeviceID: String?
    private var stopping = false
    private let queue = DispatchQueue(label: "meetingscribe.capture")

    static func availableSources() async -> [AudioSource] {
        var sources = [AudioSource(name: "All system audio (recommended)", bundleID: nil)]
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return sources
        }
        let apps = content.applications
            .filter { !$0.applicationName.isEmpty && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .sorted { $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending }
        var seen = Set<String>()
        for app in apps where seen.insert(app.bundleIdentifier).inserted {
            sources.append(AudioSource(name: app.applicationName, bundleID: app.bundleIdentifier))
        }
        return sources
    }

    func start(source: AudioSource, folder: URL, micDeviceID: String? = nil) async throws {
        guard !isRecording else { return }
        let segments = SegmentStore.segmentsFolder(folder)
        try FileManager.default.createDirectory(at: segments, withIntermediateDirectories: true)

        let hostStart = CMClockGetTime(CMClockGetHostTimeClock())
        let output = CaptureOutput(
            system: SegmentedTrackWriter(folder: segments, prefix: "others", hostStart: hostStart,
                                         segmentLength: Self.segmentLength),
            mic: SegmentedTrackWriter(folder: segments, prefix: "me", hostStart: hostStart,
                                      segmentLength: Self.segmentLength)
        )
        output.onStop = { [weak self] error in
            Task { @MainActor in await self?.handleStreamError(error) }
        }
        self.source = source
        self.micDeviceID = micDeviceID
        self.stream = try await startStream(output: output)
        self.output = output
        self.startedAt = Date()
        self.failure = nil
        self.restarts = 0
        self.stopping = false
        self.isRecording = true
    }

    private func startStream(output: CaptureOutput) async throws -> SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw AppError("No display found for capture.")
        }
        let filter: SCContentFilter
        if let id = source?.bundleID, let app = content.applications.first(where: { $0.bundleIdentifier == id }) {
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        } else {
            let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        }

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.captureMicrophone = true
        if let micDeviceID { config.microphoneCaptureDeviceID = micDeviceID }
        // Video is required by the API but we discard it: keep it tiny.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: queue)
        try await stream.startCapture()
        return stream
    }

    /// Capture can die when audio devices change (AirPods connect, display unplugged…).
    /// Save what we have and try to restart into new segments on the same timeline.
    private func handleStreamError(_ error: Error) async {
        guard isRecording, !stopping, let output else { return }
        NSLog("Capture stopped with error: \(error). Restarting.")
        finalizeSegments()
        stream = nil
        for attempt in 1...5 {
            try? await Task.sleep(for: .seconds(Double(attempt) * 2))
            guard isRecording, !stopping else { return }
            if let s = try? await startStream(output: output) {
                stream = s
                restarts += 1
                return
            }
        }
        failure = "Recording stopped unexpectedly and couldn't restart: \(error.localizedDescription)"
    }

    /// Close the segments in progress right now (e.g. the Mac is about to sleep).
    func finalizeSegments() {
        guard let output else { return }
        queue.sync {
            output.system.close()
            output.mic.close()
        }
    }

    /// Seconds since either track last had sound above the silence threshold.
    func secondsSinceSound() -> Double {
        guard let output, let startedAt else { return 0 }
        let elapsed = Date().timeIntervalSince(startedAt)
        let last = queue.sync { max(output.system.lastSoundAt, output.mic.lastSoundAt) }
        return max(0, elapsed - last)
    }

    /// Loudness of each track since the last call, for the live display.
    func takeLevels() -> (me: Float, others: Float) {
        guard let output else { return (0, 0) }
        return queue.sync {
            defer { output.mic.peakLevel = 0; output.system.peakLevel = 0 }
            return (output.mic.peakLevel, output.system.peakLevel)
        }
    }

    /// Stops capture and finalizes all segments. Returns the wall-clock duration.
    @discardableResult
    func stop() async -> Double {
        guard isRecording else { return 0 }
        stopping = true
        if let stream { try? await stream.stopCapture() }
        finalizeSegments()
        if let err = output.flatMap({ o in queue.sync { o.system.error ?? o.mic.error } }) {
            NSLog("Audio write error: \(err)")
        }
        let duration = Date().timeIntervalSince(startedAt ?? Date())
        stream = nil
        output = nil
        isRecording = false
        startedAt = nil
        return duration
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

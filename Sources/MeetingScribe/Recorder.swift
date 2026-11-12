import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Writes one audio track (system audio or microphone) to an AAC .m4a file.
final class AudioTrackWriter {
    let url: URL
    private var file: AVAudioFile?
    private(set) var firstPTS: CMTime?
    private(set) var error: Error?

    init(url: URL) { self.url = url }

    func append(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid,
              let desc = sampleBuffer.formatDescription,
              var asbd = desc.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &asbd) else { return }

        if file == nil {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 96_000 * Int(format.channelCount),
            ]
            do {
                file = try AVAudioFile(forWriting: url, settings: settings,
                                       commonFormat: format.commonFormat,
                                       interleaved: format.isInterleaved)
                firstPTS = sampleBuffer.presentationTimeStamp
            } catch {
                self.error = error
                return
            }
        }

        do {
            try sampleBuffer.withAudioBufferList { abl, _ in
                guard let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: abl.unsafePointer) else { return }
                try file?.write(from: pcm)
            }
        } catch {
            self.error = error
        }
    }

    func close() { file = nil } // AVAudioFile finalizes on deinit
}

/// Receives ScreenCaptureKit buffers. All callbacks arrive on one serial queue.
final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let system: AudioTrackWriter
    let mic: AudioTrackWriter
    var onStop: ((Error) -> Void)?

    init(system: AudioTrackWriter, mic: AudioTrackWriter) {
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

struct RecordingResult {
    let systemURL: URL
    let micURL: URL
    let systemOffset: Double
    let micOffset: Double
    let duration: Double
}

@MainActor
final class Recorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var startedAt: Date?

    private var stream: SCStream?
    private var output: CaptureOutput?
    private let queue = DispatchQueue(label: "meetingscribe.capture")
    private var hostStart: CMTime = .zero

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
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw AppError("No display found for capture.")
        }

        let filter: SCContentFilter
        if let id = source.bundleID, let app = content.applications.first(where: { $0.bundleIdentifier == id }) {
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

        let output = CaptureOutput(
            system: AudioTrackWriter(url: folder.appendingPathComponent("others.m4a")),
            mic: AudioTrackWriter(url: folder.appendingPathComponent("me.m4a"))
        )
        output.onStop = { [weak self] error in
            Task { @MainActor in
                self?.isRecording = false
                NSLog("Capture stopped with error: \(error)")
            }
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: queue)

        hostStart = CMClockGetTime(CMClockGetHostTimeClock())
        try await stream.startCapture()

        self.stream = stream
        self.output = output
        self.startedAt = Date()
        self.isRecording = true
    }

    func stop() async throws -> RecordingResult {
        guard let stream, let output else { throw AppError("Not recording.") }
        try? await stream.stopCapture()
        // Drain the capture queue, then close files so AAC is finalized.
        queue.sync {
            output.system.close()
            output.mic.close()
        }
        let duration = Date().timeIntervalSince(startedAt ?? Date())
        self.stream = nil
        self.output = nil
        self.isRecording = false
        self.startedAt = nil

        if let err = output.system.error ?? output.mic.error {
            NSLog("Audio write error: \(err)")
        }

        func offset(_ w: AudioTrackWriter) -> Double {
            guard let pts = w.firstPTS else { return 0 }
            return max(0, CMTimeGetSeconds(CMTimeSubtract(pts, hostStart)))
        }
        return RecordingResult(
            systemURL: output.system.url,
            micURL: output.mic.url,
            systemOffset: offset(output.system),
            micOffset: offset(output.mic),
            duration: duration
        )
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

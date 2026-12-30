import AVFoundation
import SwiftUI

/// Which side of the meeting to listen to.
enum Channel: String, CaseIterable, Identifiable {
    case both = "Both", me = "Me", others = "Others"
    var id: String { rawValue }
}

/// Plays a meeting's two tracks (me + others) together, lined up by their recorded offsets.
@MainActor
final class MeetingPlayer: ObservableObject {
    @Published private(set) var isReady = false
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0
    @Published var time: Double = 0
    /// True while the user drags the slider, so playback updates don't fight the drag.
    @Published var isScrubbing = false
    /// The other track is muted, so switching mid-playback keeps the position.
    @Published var channel: Channel = .both { didSet { applyChannel() } }
    /// Tracks that could be read. The channel choice only makes sense with both.
    @Published private(set) var available: Set<Channel> = []

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var tracks: [Channel: CMPersistentTrackID] = [:]
    private var micURL: URL?

    func load(_ meeting: Meeting) async {
        let mic = meeting.micURL
        guard !isReady || mic != micURL else { return }
        let composition = AVMutableComposition()
        var loaded: [Channel: CMPersistentTrackID] = [:]
        for (channel, url, offset) in [(Channel.me, mic, meeting.micOffset),
                                       (Channel.others, meeting.systemURL, meeting.systemOffset)] {
            // A track may be missing or unreadable; play whichever ones work.
            let asset = AVURLAsset(url: url)
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  let range = try? await source.load(.timeRange),
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            do {
                try track.insertTimeRange(range, of: source, at: CMTime(seconds: offset, preferredTimescale: 48_000))
                loaded[channel] = track.trackID
            } catch {
                composition.removeTrack(track)
            }
        }
        let total = composition.duration.seconds
        guard !Task.isCancelled, total.isFinite, total > 0 else { return }

        // The mic track was cleaned while this meeting was open: swap it in and carry on from the same place.
        let resume = isReady ? (time: time, playing: isPlaying) : nil
        if resume != nil { unload() }
        micURL = mic

        let item = AVPlayerItem(asset: composition)
        player.replaceCurrentItem(with: item)
        tracks = loaded
        available = Set(loaded.keys)
        applyChannel()
        duration = total
        isReady = true

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 5), queue: .main
        ) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.isScrubbing else { return }
                self.time = min(t.seconds, self.duration)
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying = false
                if !self.isScrubbing { self.time = self.duration }
            }
        }
        if let resume {
            seek(to: resume.time)
            if resume.playing { play() }
        }
    }

    private func applyChannel() {
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map { track, id in
            let parameters = AVMutableAudioMixInputParameters()
            parameters.trackID = id
            parameters.setVolume(channel == .both || channel == track ? 1 : 0, at: .zero)
            return parameters
        }
        player.currentItem?.audioMix = mix
    }

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard isReady else { return }
        if time >= duration - 0.1 { seek(to: 0) } // at the end: start over
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func seek(to seconds: Double) {
        time = min(max(0, seconds), duration)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func unload() {
        pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        player.replaceCurrentItem(with: nil)
        isReady = false
        time = 0
    }
}

/// A request to play from a time, e.g. a click in the transcript.
struct PlaybackJump: Equatable {
    let id = UUID() // so clicking the same time twice jumps twice
    let time: Double
}

/// Play/pause, 15-second skips, and a volume waveform above a position slider for one meeting.
struct PlayerBar: View {
    @EnvironmentObject var recorder: Recorder
    @StateObject private var player = MeetingPlayer()
    @State private var levels: Waveform.Levels?
    let meeting: Meeting
    var jump: PlaybackJump?

    var body: some View {
        Group {
            if player.isReady {
                VStack(spacing: 6) {
                    WaveformView(levels: levels, channel: shownChannel, progress: player.time / player.duration) { position, done in
                        player.isScrubbing = !done
                        player.time = position * player.duration
                        if done { player.seek(to: player.time) }
                    }
                    .frame(height: 92)
                    .padding(.horizontal, 8) // line up with the travel of the slider's knob
                    Slider(value: $player.time, in: 0...player.duration) { editing in
                        player.isScrubbing = editing
                        if !editing { player.seek(to: player.time) }
                    }
                    .tint(.white)
                    .accessibilityLabel("Playback position")
                    .accessibilityValue(Transcriber.timestamp(player.time))
                    HStack(spacing: 16) {
                        button(player.isPlaying ? "Pause" : "Play",
                               player.isPlaying ? "pause.circle.fill" : "play.circle.fill", size: 38) { player.toggle() }
                        button("Back 15 seconds", "gobackward.15", size: 19) { player.seek(to: player.time - 15) }
                        button("Forward 15 seconds", "goforward.15", size: 19) { player.seek(to: player.time + 15) }
                        Text("\(Text(Transcriber.timestamp(player.time)).fontWeight(.semibold)) \(Text("/ \(Transcriber.timestamp(player.duration))").foregroundStyle(.white.opacity(0.7)))")
                            .monospacedDigit().lineLimit(1).fixedSize()
                        Spacer(minLength: 0)
                        if player.available.count > 1 { ChannelPicker(channel: $player.channel).fixedSize() }
                    }
                    .padding(.top, 2)
                }
                // Playing out loud would end up in the new recording through the mic.
                .disabled(recorder.isRecording)
                .opacity(recorder.isRecording ? 0.5 : 1)
                .help(recorder.isRecording ? "Playback is off while recording" : "")
            } else {
                Color.clear.frame(height: 0)
            }
        }
        // Reloads when status changes, e.g. once a recovered recording has been joined.
        .task(id: meeting.status) {
            await player.load(meeting)
            if player.isReady { // cached, unless the audio changed
                levels = await Waveform.load(for: meeting, duration: player.duration)
            }
        }
        .onChange(of: recorder.isRecording) { _, recording in if recording { player.pause() } }
        .onChange(of: jump) { _, jump in
            guard let jump, player.isReady, !recorder.isRecording else { return }
            player.seek(to: jump.time)
            player.play()
        }
        .onDisappear { player.unload() }
    }

    /// With one readable track there is nothing to split: draw just that one.
    private var shownChannel: Channel {
        player.available.count == 1 ? player.available.first! : player.channel
    }

    private func button(_ label: String, _ icon: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: size)).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .help(label)
            .accessibilityLabel(label)
    }
}

/// Whose voice to hear. Doubles as the waveform's colour key.
private struct ChannelPicker: View {
    @Binding var channel: Channel

    var body: some View {
        HStack(spacing: 2) {
            option(.both, [])
            option(.me, [Theme.meOnBand])
            option(.others, [Theme.othersOnBand])
        }
        .padding(3)
        .background(.white.opacity(0.12), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Listen to")
    }

    private func option(_ value: Channel, _ dots: [Color]) -> some View {
        Button { channel = value } label: {
            HStack(spacing: 6) {
                ForEach(dots, id: \.self) { Circle().fill($0).frame(width: 8, height: 8) }
                Text(value.rawValue).fontWeight(.medium)
            }
            .padding(.horizontal, 12).frame(height: 26)
            .background(.white.opacity(channel == value ? 0.22 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(channel == value ? .isSelected : [])
    }
}

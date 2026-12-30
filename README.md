<p align="center">
  <img src="Resources/icon_1024.png" width="128" alt="MeetingScribe icon">
</p>

<h1 align="center">MeetingScribe</h1>

<p align="center">
  Record Microsoft Teams (or any) meetings on your Mac, transcribe them, and get an AI summary.<br>
  <b>Free and on-device by default</b>. No account, no cloud, no subscription.
</p>

<p align="center">
  <a href="https://vyacheslav-kara.github.io/MeetingScribe/">Website</a> ·
  <a href="../../releases/latest">Download</a>
</p>

<p align="center">
  <img src="docs/img/summary-light.webp" alt="A meeting in MeetingScribe, with waveform, summary and action items">
</p>

---

## Features

- **Records both sides of the call**: your microphone ("Me") and system audio ("Others") as two separate tracks.
- **No headphones needed**: when the call plays through your speakers, the other voices are removed from your mic track, so their words don't show up twice.
- **On-device transcription** with Apple's Speech framework (`SpeechAnalyzer`), with timestamps and speaker labels.
- **On-device summaries** with Apple Intelligence (Foundation Models). Free, private, works offline.
- **Optional Claude summaries** for higher quality on long meetings (bring your own Anthropic API key).
- Structured summary: TL;DR, key points, decisions, action items (checklist), open questions.
- **Built-in player**: listen to both sides of a meeting, or only you or the others, with a waveform that shows who spoke when (you above the line, others below), a position slider and 15-second skips. Click a time in the transcript to play from there.
- **Live levels while recording**: see at a glance that both your voice and the others are being heard.
- Works with Teams, Zoom, Meet, Slack huddles, or anything that plays audio.
- **Hard to lose a recording**: audio is saved every minute, and recording stops and saves on its own (see [Safety](#safety)).
- Everything is saved as plain files in `~/Documents/MeetingScribe/`.

## Requirements

- macOS 26 (Tahoe) or later. Apple silicon recommended.
- Apple Intelligence turned on, for free summaries (System Settings → Apple Intelligence & Siri).
- To build from source: Xcode 26 / Swift 6.2 or later.

## Install

### Download

1. Download `MeetingScribe.zip` from the [latest release](../../releases/latest).
2. Unzip it and move `MeetingScribe.app` to `/Applications`.
3. Open it. The app is signed and notarized by Apple, so macOS only asks you to confirm the first launch.

### Build from source

```bash
git clone https://github.com/vyacheslav-kara/MeetingScribe.git
cd MeetingScribe
./build.sh install     # builds, signs, and copies to /Applications
```

Other options:

| Command | What it does |
|---|---|
| `./build.sh` | Build `build/MeetingScribe.app` |
| `./build.sh install` | Build and install to `/Applications` |
| `./build.sh package` | Build and create `build/MeetingScribe.zip` for distribution |

The build script signs with your "Developer ID Application" certificate if you have one, or else "Apple Development", so macOS remembers the app's permissions across rebuilds. Otherwise it signs ad-hoc.

With a Developer ID, `package` also notarizes the app. Save your login once with `xcrun notarytool store-credentials "MeetingScribe"`.

## Usage

1. Open MeetingScribe and grant the permissions on first run:
   - **Microphone**: your voice.
   - **Screen & System Audio Recording**: other participants' audio. No video is saved.
2. Optionally type a meeting title, then press **Record** (⌘R).
3. When the meeting ends, press **Stop & Summarize** (⌘.).
4. The app transcribes both tracks, merges them by time, and writes the summary.

Use the **⋯** menu on a meeting to transcribe or summarize again, or show the files in Finder. **Copy** copies the summary or transcript, whichever is showing. Press ⌘F in a transcript to find words.

> **Tip:** Headphones still give the best result. With speakers, words you say while someone else is talking can get lost.

## Safety

Forgot to press Stop? Closed the lid? MeetingScribe keeps the audio anyway:

| Situation | What happens |
|---|---|
| App crashes, force quit, power loss | Audio is written in 1-minute parts, so at most the last minute is lost. On next launch, the recording is recovered and processed. |
| Mac goes to sleep | Recording stops and is saved before sleep, then processed. |
| Meeting ended but you forgot to stop | Auto-stops after 5 min with no sound on either track (configurable). |
| Very long recording | Auto-stops at 4 hours (configurable). |
| You quit the app | Audio is saved first and processed on next launch. |
| Audio device changes (AirPods, display) | Capture restarts automatically; the timeline stays correct. |
| Disk almost full | Won't start below 500 MB free; stops and saves below 200 MB. |

A red dot in the menu bar shows while recording, with a Stop button. You get a notification when recording stops on its own.

## Settings (⌘,)

| Setting | Options |
|---|---|
| Summarize with | **Apple Intelligence** (free, on-device, default) or **Claude** (needs API key) |
| Anthropic API key | Stored in your macOS Keychain. Get one at [console.anthropic.com](https://console.anthropic.com). |
| Stop after silence | Never, 2, 5 (default), 10, 15, 30 min |
| Longest recording | No limit, 1–8 h (default 4 h) |
| Meeting language | Any language supported by on-device speech recognition. The model downloads automatically. |

## How it works

```
ScreenCaptureKit ──┬─ system audio ─→ others.m4a ─┐
                   └─ microphone ───→ me.m4a ─────┤
                                                  ▼
                     SpeechAnalyzer (on-device) → transcript.md
                                                  ▼
          Apple Intelligence (on-device)  or  Claude API → summary.md
```

- **Recording**: one `SCStream` captures system audio and the microphone (macOS 15+ API). Each track is written as 1-minute AAC parts in `segments/`, named by their time offset. When recording stops they're joined into `me.m4a` and `others.m4a` (gaps filled with silence) and the parts are deleted.
- **Echo removal**: the system audio is exactly what your speakers played, so the app works out how it reached the mic and subtracts it. The result is saved as `me_clean.m4a`; `me.m4a` is never changed. Skipped if the mic didn't pick up the speakers.
- **Transcription**: each track is transcribed separately, then segments are merged in time order and labeled "Me" / "Others".
- **Summarization (on-device)**: the Apple model has a small context window, so long transcripts are summarized in chunks first, then the notes are combined into the final summary.
- **Summarization (Claude)**: the full transcript goes to the Claude Messages API in one request.

Each meeting is a folder:

```
~/Documents/MeetingScribe/2026-11-12_14-30-00/
├── me.m4a
├── me_clean.m4a      (only if the call played through speakers)
├── others.m4a
├── transcript.md
├── summary.md
└── meeting.json
```

## Privacy

- With the default settings, audio, transcripts, and summaries **never leave your Mac**.
- If you choose Claude, only the transcript text is sent to Anthropic's API. Audio is never uploaded.
- Your API key is stored in the macOS Keychain.
- **Recording laws vary.** Tell participants you're recording and get consent where required.

## Limitations

- "Others" is one combined track. Individual remote speakers aren't separated (the summary uses names when they're mentioned).
- On-device summaries are less detailed than Claude's on long meetings.
- The per-app capture option can miss Teams audio, because Teams plays sound through helper processes. Use "All system audio" (the default).

## Project structure

```
Sources/MeetingScribe/
├── App.swift              App, window and menu bar item
├── Theme.swift            Colors and shared styles
├── Sidebar.swift          Meeting list and recording controls
├── LiveView.swift         Screen shown while recording, with live levels
├── MeetingDetail.swift    A meeting's header, player and tabs
├── SummaryView.swift      Summary laid out as sections
├── TranscriptView.swift   Transcript with clickable times
├── SettingsView.swift     Settings window
├── AppModel.swift         Meeting storage and the record → transcribe → summarize pipeline
├── Recorder.swift         ScreenCaptureKit capture, 1-minute segments, auto-restart
├── PlayerBar.swift        Playback of both tracks, with slider
├── Waveform.swift         Volume waveform shown above the slider
├── EchoRemover.swift      Removes the speakers' sound from the mic track
├── SegmentStore.swift     Joins segments into one file per track
├── Transcriber.swift      SpeechAnalyzer transcription and merging
├── LocalSummarizer.swift  Apple Intelligence summaries (chunked)
└── Summarizer.swift       Claude API summaries and Keychain storage
Resources/                 Info.plist, app icon, icon generator script
build.sh                   Build, install, and package script
```

## Contributing

Issues and pull requests are welcome.

## License

[MIT](LICENSE)

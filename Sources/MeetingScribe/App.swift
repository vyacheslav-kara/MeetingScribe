import AppKit
import SwiftUI

@main
struct MeetingScribeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared
    @StateObject private var recorder = AppModel.shared.recorder

    var body: some Scene {
        WindowGroup("MeetingScribe") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.recorder)
                .tint(Theme.accent)
                .frame(minWidth: 820, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
        Settings {
            SettingsView().environmentObject(model).tint(Theme.accent)
        }
        // Red dot in the menu bar while recording, so it's hard to forget.
        MenuBarExtra(isInserted: .constant(recorder.isRecording)) {
            MenuBarContent().environmentObject(model).environmentObject(recorder)
        } label: {
            Image(systemName: "record.circle.fill")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Quitting while recording: finalize the audio first, and process it on next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        guard model.isRecording else { return .terminateNow }
        Task { @MainActor in
            await model.stopForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        if let start = recorder.startedAt {
            Text("Recording since \(start.formatted(date: .omitted, time: .shortened))")
        }
        Button("Stop & Summarize") { Task { await model.stopRecording() } }
        Divider()
        Button("Open MeetingScribe") {
            NSApp.activate()
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 300)
        } detail: {
            VStack(spacing: 0) {
                if let meeting = model.meetings.first(where: { $0.id == model.selection }) {
                    if meeting.status == "recording", model.isRecording {
                        LiveView(meeting: meeting)
                    } else {
                        MeetingDetail(meeting: meeting)
                    }
                } else {
                    ContentUnavailableView {
                        Label(model.meetings.isEmpty ? "No meetings yet" : "No meeting selected", systemImage: "waveform")
                    } description: {
                        Text("Press Record when your call starts. Your voice and everyone else's are saved and transcribed on this Mac.")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let error = model.errorMessage { ErrorBanner(message: error) { model.errorMessage = nil } }
            }
        }
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.record)
            Text(message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", action: dismiss).buttonStyle(.borderless)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
        .padding(16)
    }
}

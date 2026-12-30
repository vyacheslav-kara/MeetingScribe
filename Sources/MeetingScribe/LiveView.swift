import SwiftUI

/// Shown while recording: the time, and a live level per voice so you can see both are being heard.
struct LiveView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var recorder: Recorder
    let meeting: Meeting
    @State private var me = [Float](repeating: 0, count: 160)
    @State private var others = [Float](repeating: 0, count: 160)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(meeting.headline).font(.title2.weight(.semibold))
            if let start = recorder.startedAt {
                ElapsedTime(start: start).font(.system(size: 76, weight: .bold)).padding(.top, 2)
            }
            Spacer(minLength: 20)
            VStack(spacing: 28) {
                LiveTrack(name: "You", levels: me, color: Theme.meOnBand)
                LiveTrack(name: "Others", levels: others, color: Theme.othersOnBand)
            }
            Spacer(minLength: 20)
            Text(note).font(.title3).foregroundStyle(model.silentFor >= 60 ? Color(hex: 0xFFC46B) : .white.opacity(0.8))
        }
        .padding(.horizontal, Theme.gutter).padding(.top, 4).padding(.bottom, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .background(Theme.band.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                let level = recorder.takeLevels()
                me = me.dropFirst() + [level.me]
                others = others.dropFirst() + [level.others]
            }
        }
    }

    private var note: String {
        let limit = model.autoStopSilenceMinutes
        if limit > 0, model.silentFor >= 60 {
            let left = max(1, Int(((Double(limit * 60) - model.silentFor) / 60).rounded(.up)))
            return "No sound for \(Int(model.silentFor / 60)) min. Stops in about \(left) min."
        }
        var note = "Saved every minute."
        if limit > 0 { note += " Stops after \(limit) min of silence." }
        if recorder.restarts > 0 { note += " Reconnected \(recorder.restarts)×." }
        return note
    }
}

struct LiveTrack: View {
    let name: String
    let levels: [Float]
    let color: Color

    var body: some View {
        HStack(spacing: 16) {
            Text(name).font(.title3.weight(.semibold)).foregroundStyle(color).frame(width: 66, alignment: .leading)
            Canvas { ctx, size in
                let step = size.width / CGFloat(levels.count)
                for (i, level) in levels.enumerated() {
                    // Speech is around 0.02–0.2; the square root keeps quiet voices visible.
                    let h = max(3, min(1, CGFloat(level.squareRoot()) * 2) * size.height)
                    let rect = CGRect(x: CGFloat(i) * step, y: (size.height - h) / 2, width: max(2, step * 0.6), height: h)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(color.opacity(level > 0.002 ? 1 : 0.4)))
                }
            }
            .frame(height: 90)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name): \((levels.suffix(20).max() ?? 0) > 0.01 ? "sound" : "quiet")")
    }
}

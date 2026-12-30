import AppKit
import SwiftUI

/// Colours come from the app icon: indigo ground, recording red, and one colour per voice.
enum Theme {
    static let band = dynamic(light: 0x2F2477, dark: 0x251C60)
    static let accent = dynamic(light: 0x5B3FD1, dark: 0xA896FF)
    static let record = dynamic(light: 0xD9252F, dark: 0xE5383F)

    /// Voice colours for text on the window background.
    static let me = accent
    static let others = dynamic(light: 0x0B7280, dark: 0x62D2DC)
    /// The same voices on the indigo band.
    static let meOnBand = Color(hex: 0xCFC4FF)
    static let othersOnBand = Color(hex: 0x74DDE5)

    static let gutter: CGFloat = 28

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: nsDynamic(light: light, dark: dark))
    }

    static func nsDynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            NSColor(Color(hex: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light))
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

extension Meeting {
    /// True when the user didn't type a title, so the title only repeats the date.
    var hasDefaultTitle: Bool {
        title == "Meeting \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    var headline: String {
        hasDefaultTitle ? date.formatted(.dateTime.weekday(.wide).day().month(.wide)) : title
    }

    var length: String {
        let s = Int(duration.rounded())
        if s < 60 { return "\(s) s" }
        let m = Int((duration / 60).rounded())
        return m < 60 ? "\(m) min" : "\(m / 60) h \(m % 60) min"
    }
}

/// Solid red button for starting and stopping a recording.
struct RecordButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(Theme.record.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 9))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
    }
}

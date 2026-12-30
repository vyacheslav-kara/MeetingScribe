import AppKit
import SwiftUI

/// The transcript in columns: time, speaker, words. Clicking a time plays the audio from there.
/// An AppKit text view, so hours of text scroll smoothly, can be selected across lines, and ⌘F finds words.
struct TranscriptView: NSViewRepresentable {
    let text: String
    let onTime: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainer?.lineFragmentPadding = 0
        view.textContainerInset = NSSize(width: Theme.gutter, height: 10)
        view.linkTextAttributes = [.foregroundColor: Self.timeColor, .cursor: NSCursor.pointingHand]
        view.delegate = context.coordinator
        view.setAccessibilityLabel("Transcript")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onTime = onTime
        guard context.coordinator.shown != text, let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.shown = text
        view.textStorage?.setAttributedString(Self.styled(text))
        view.scrollToBeginningOfDocument(nil)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var shown: String?
        var onTime: (Double) -> Void = { _ in }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, let time = TranscriptView.time(from: url) else { return false }
            onTime(time)
            return true
        }
    }

    // MARK: Text

    private static let timeColor = NSColor(Theme.accent)

    static func styled(_ text: String) -> NSAttributedString {
        let size: CGFloat = 14
        let body = NSFont.systemFont(ofSize: size)
        let bold = NSFont.systemFont(ofSize: size, weight: .semibold)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: size - 1, weight: .regular)

        func columns(_ stops: [CGFloat]) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.tabStops = stops.map { NSTextTab(textAlignment: .left, location: $0) }
            p.headIndent = stops.last ?? 0
            p.tailIndent = 860 // a comfortable line length in wide windows
            p.lineSpacing = 2
            p.paragraphSpacing = 8
            return p
        }
        let withSpeaker = columns([76, 142]), withoutSpeaker = columns([76]), plain = columns([])

        let result = NSMutableAttributedString()
        func add(_ s: String, _ font: NSFont, _ color: NSColor, _ style: NSParagraphStyle, link: URL? = nil) {
            var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
            if let link { a[.link] = link }
            result.append(NSAttributedString(string: s, attributes: a))
        }

        for line in text.split(separator: "\n") {
            guard let match = line.prefixMatch(of: #/\[(\d+):(\d\d):(\d\d)\] ?(?:(Me|Others): )?/#),
                  let h = Int(match.1), let m = Int(match.2), let s = Int(match.3) else {
                add(line + "\n", body, .secondaryLabelColor, plain)
                continue
            }
            let seconds = h * 3600 + m * 60 + s
            let style = match.4 == nil ? withoutSpeaker : withSpeaker
            add(Transcriber.timestamp(Double(seconds)), digits, timeColor, style, link: url(for: seconds))
            if let speaker = match.4 {
                add("\t\(speaker)", bold, NSColor(speaker == "Me" ? Theme.me : Theme.others), style)
            }
            add("\t\(line[match.range.upperBound...])\n", body, .labelColor, style)
        }
        return result
    }

    static func url(for seconds: Int) -> URL { URL(string: "meetingscribe-time:\(seconds)")! }

    static func time(from url: URL) -> Double? {
        guard url.scheme == "meetingscribe-time" else { return nil }
        return Double(url.absoluteString.dropFirst("meetingscribe-time:".count))
    }
}

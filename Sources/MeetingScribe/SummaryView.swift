import SwiftUI

/// A summary's Markdown as sections, so decisions and action items can sit beside the discussion.
struct SummaryDocument {
    enum Block: Equatable {
        case subheading(String)
        case bullet(String, indent: Int)
        case task(String, done: Bool)
        case paragraph(String)
        case table([[String]])
    }

    struct Section: Identifiable {
        let id: Int
        let title: String
        var blocks: [Block]

        var isLead: Bool { ["tl;dr", "tldr"].contains(title.lowercased()) }
        /// What came out of the meeting, as opposed to what was talked about.
        var isOutcome: Bool {
            let t = title.lowercased()
            return ["action", "decision", "open question", "next step"].contains { t.contains($0) }
        }
    }

    private(set) var sections: [Section] = []

    init(_ text: String) {
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if t.hasPrefix("### ") {
                add(.subheading(String(t.dropFirst(4))))
            } else if t.hasPrefix("## ") || t.hasPrefix("# ") {
                open(String(t.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces))
            } else if t.hasPrefix("- [ ] ") {
                add(.task(String(t.dropFirst(6)), done: false))
            } else if t.lowercased().hasPrefix("- [x] ") {
                add(.task(String(t.dropFirst(6)), done: true))
            } else if t.hasPrefix("- ") || t.hasPrefix("* ") {
                add(.bullet(String(t.dropFirst(2)), indent: line.prefix { $0 == " " }.count / 2))
            } else if t.hasPrefix("|") {
                addRow(t)
            } else {
                add(.paragraph(t))
            }
        }
        sections.removeAll { $0.title.isEmpty && $0.blocks.isEmpty }
    }

    /// The on-device model sometimes writes the same heading twice: continue the first one.
    private var current = 0
    private mutating func open(_ title: String) {
        if let i = sections.firstIndex(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) {
            current = i
        } else {
            sections.append(Section(id: sections.count, title: title, blocks: []))
            current = sections.count - 1
        }
    }

    private mutating func add(_ block: Block) {
        if sections.isEmpty { open("") }
        sections[current].blocks.append(block)
    }

    private mutating func addRow(_ line: String) {
        let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "| ")).components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) { return } // |---|---|
        if !sections.isEmpty, case .table(let rows)? = sections[current].blocks.last {
            sections[current].blocks[sections[current].blocks.count - 1] = .table(rows + [cells])
        } else {
            add(.table([cells]))
        }
    }
}

struct SummaryView: View {
    private let document: SummaryDocument

    init(text: String) { document = SummaryDocument(text) }

    var body: some View {
        let main = document.sections.filter { !$0.isOutcome }
        let outcomes = document.sections.filter(\.isOutcome)

        // The width is read here, not kept in state: storing it made layout chase itself forever.
        GeometryReader { geo in scroll(main, outcomes, width: geo.size.width) }
    }

    private func scroll(_ main: [SummaryDocument.Section], _ outcomes: [SummaryDocument.Section], width: CGFloat) -> some View {
        ScrollView {
            Group {
                if width >= 820, !main.isEmpty, !outcomes.isEmpty {
                    HStack(alignment: .top, spacing: 48) {
                        column(main).frame(maxWidth: 720, alignment: .leading)
                        column(outcomes).frame(width: min(400, width * 0.34), alignment: .leading)
                    }
                } else {
                    column(document.sections).frame(maxWidth: 720, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.gutter).padding(.top, 10).padding(.bottom, 36)
            .textSelection(.enabled)
        }
    }

    private func column(_ sections: [SummaryDocument.Section]) -> some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach(sections) { SectionView(section: $0) }
        }
    }
}

private struct SectionView: View {
    let section: SummaryDocument.Section

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !section.title.isEmpty, !section.isLead {
                inline(section.title).font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader).padding(.bottom, 1)
            }
            ForEach(Array(section.blocks.enumerated()), id: \.offset) { _, block in row(block) }
        }
        .font(.system(size: section.isLead ? 17 : 14)).lineSpacing(section.isLead ? 5 : 3)
    }

    @ViewBuilder private func row(_ block: SummaryDocument.Block) -> some View {
        switch block {
        case .subheading(let text):
            inline(text).font(.headline).padding(.top, 6)
        case .paragraph(let text):
            inline(text).fixedSize(horizontal: false, vertical: true)
        case .bullet(let text, _) where isNone(text), .task(let text, _) where isNone(text):
            Text("None").foregroundStyle(.secondary)
        case .bullet(let text, let indent):
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Circle().fill(Theme.accent).frame(width: 5, height: 5).offset(y: -4)
                inline(text).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(indent) * 16)
        case .task(let text, let done):
            let item = ActionItem(text)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: done ? "checkmark.square.fill" : "square").foregroundStyle(Theme.accent)
                    .accessibilityLabel(done ? "Done" : "To do")
                VStack(alignment: .leading, spacing: 2) {
                    inline(item.text).fixedSize(horizontal: false, vertical: true)
                    if let owner = item.owner {
                        let due = Text(item.due.map { " · \($0)" } ?? "").foregroundStyle(.secondary)
                        Text("\(Text(owner).foregroundStyle(owner == "Me" ? Theme.me : Theme.others).fontWeight(.semibold))\(due)")
                            .font(.callout)
                    }
                }
            }
        case .table(let rows):
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, cells in
                    GridRow {
                        ForEach(Array(cells.enumerated()), id: \.offset) { j, cell in
                            inline(cell).fontWeight(i == 0 || j == 0 ? .semibold : .regular)
                                .foregroundStyle(i == 0 ? .secondary : .primary)
                        }
                    }
                    if i < rows.count - 1 { Divider() }
                }
            }
        }
    }

    private func isNone(_ text: String) -> Bool {
        ["none", "none."].contains(text.lowercased())
    }

    private func inline(_ s: String) -> Text {
        Text((try? AttributedString(markdown: s)) ?? AttributedString(s))
    }
}

/// Splits "Send the report – Anna – Friday" into task, owner and due date.
struct ActionItem: Equatable {
    var text: String
    var owner: String?
    var due: String?

    init(_ raw: String) {
        text = raw
        let parts = raw.replacingOccurrences(of: " — ", with: " – ").components(separatedBy: " – ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // Only when it clearly has the shape; anything else is shown exactly as written.
        guard parts.count == 3, !parts[1].isEmpty, parts[1].count <= 30 else { return }
        text = parts[0]
        owner = parts[1]
        let unknown = ["not specified", "unspecified", "unspecified date", "date not specified", "none", "n/a", ""]
        let trimmed = parts[2].trimmingCharacters(in: CharacterSet(charactersIn: "[](). "))
        due = unknown.contains(trimmed.lowercased()) ? nil : parts[2]
    }
}

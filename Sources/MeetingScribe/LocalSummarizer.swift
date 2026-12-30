import Foundation
import FoundationModels

/// Free, on-device summaries with Apple Intelligence (Foundation Models framework, macOS 26+).
/// The on-device model has a small context window (~4K tokens), so long transcripts are
/// summarized in chunks first ("notes"), then the notes are combined into the final summary.
enum LocalSummarizer {
    /// ~1.3K tokens per chunk keeps prompt + instructions + output well inside the window.
    static let chunkChars = 4500

    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(.deviceNotEligible):
            return "This Mac doesn't support Apple Intelligence."
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Turn on Apple Intelligence in System Settings → Apple Intelligence & Siri."
        case .unavailable(.modelNotReady):
            return "Apple Intelligence model is still downloading. Try again later."
        case .unavailable:
            return "Apple Intelligence is unavailable."
        }
    }

    static func summarize(transcript: String, title: String,
                          progress: @escaping @MainActor (String) -> Void) async throws -> String {
        if let reason = unavailableReason { throw AppError(reason) }

        // 1. Map: condense each chunk into notes.
        var notes = chunk(transcript, size: chunkChars)
        var round = 0
        var skipped = false
        while notes.count > 1 || (round == 0 && transcript.count > chunkChars) {
            round += 1
            var condensed: [String] = []
            var declined = 0
            for (i, part) in notes.enumerated() {
                await progress("Summarizing on-device… part \(i + 1) of \(notes.count)")
                do {
                    condensed.append(try await ask(
                        instructions: notesInstructions,
                        prompt: round == 1
                            ? "Transcript excerpt:\n\(part)"
                            : "Notes from consecutive parts of one meeting:\n\(part)"
                    ))
                } catch is Declined {
                    declined += 1 // one refused part shouldn't cost the whole summary
                }
            }
            if condensed.isEmpty { throw Declined() }
            skipped = skipped || declined > 0
            notes = chunk(condensed.joined(separator: "\n\n"), size: chunkChars)
            if round > 4 { break } // safety
        }

        // 2. Reduce: write the final structured summary.
        await progress("Writing summary on-device…")
        let material = notes.first ?? ""
        let label = round == 0 ? "Transcript" : "Meeting notes"
        let summary = try await ask(
            instructions: summaryInstructions,
            prompt: "Meeting title: \(title)\n\n\(label):\n\(material)"
        )
        return skipped ? summary + "\n\n## Note\nApple Intelligence declined part of this meeting, so something may be missing." : summary
    }

    /// The model's safety filter refused the text.
    private struct Declined: LocalizedError {
        var errorDescription: String? { "Apple Intelligence declined this content. Try Claude in Settings." }
    }

    /// Real meetings contain swearing and touchy subjects. This is Apple's setting for apps that
    /// rework the user's own text, so ordinary conversation isn't refused.
    private static let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)

    private static func ask(instructions: String, prompt: String) async throws -> String {
        // Fresh session each call so earlier chunks don't eat the context window.
        let session = LanguageModelSession(model: model, instructions: instructions)
        do {
            return try await session.respond(to: prompt).content
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize:
                throw AppError("Transcript chunk too long for the on-device model.")
            case .guardrailViolation, .refusal:
                throw Declined()
            case .unsupportedLanguageOrLocale:
                throw AppError("Apple Intelligence doesn't support this meeting's language. Try Claude in Settings.")
            default:
                throw AppError("Apple Intelligence error: \(error.localizedDescription)")
            }
        }
    }

    /// Split on line boundaries so speaker turns stay intact.
    static func chunk(_ text: String, size: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        for line in text.components(separatedBy: "\n") {
            var line = line
            while line.count > size { // pathological single long line
                chunks.append(String(line.prefix(size)))
                line = String(line.dropFirst(size))
            }
            if current.count + line.count + 1 > size, !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    static let notesInstructions = """
    You condense parts of a meeting transcript into short factual notes. \
    "Me" is the person who recorded the meeting; "Others" are the other participants. \
    Keep: topics discussed, decisions, action items with owners and dates, open questions, names. \
    Drop small talk. Use short bullet points. Do not invent anything. \
    Write in the same language as the input.
    """

    static let summaryInstructions = """
    You write meeting summaries in Markdown. "Me" is the reader who recorded the meeting; \
    "Others" are the other participants (use their names if they appear). \
    Write in the same language as the input. Use exactly these sections:
    ## TL;DR
    ## Key points
    ## Decisions
    ## Action items
    ## Open questions
    Action items are a checklist using "- [ ]" with owner and due date when known. \
    Write "None" for an empty section. Be concise. Do not invent anything.
    """
}

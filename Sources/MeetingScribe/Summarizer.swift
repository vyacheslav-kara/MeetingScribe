import Foundation
import Security

/// Calls the Claude Messages API (raw HTTP; there is no official Swift SDK).
enum Summarizer {
    static let model = "claude-opus-5-5"

    static let systemPrompt = """
    You summarize meeting transcripts. The transcript was produced by automatic speech recognition, \
    so expect some misheard words; infer the intended meaning from context.

    Speaker labels: "Me" is the person who recorded the meeting (the reader of your summary). \
    "Others" is everyone else on the call mixed into one track; when the conversation reveals \
    who is speaking (names, roles), attribute statements to them by name.

    Write the summary in the same language the meeting was held in, as Markdown with these sections:
    ## TL;DR — 2-3 sentences.
    ## Key points — bullets of what was discussed.
    ## Decisions — what was agreed. Write "None" if nothing was decided.
    ## Action items — a checklist (`- [ ]`) with owner and due date when mentioned. Highlight items owned by "Me".
    ## Open questions — unresolved issues or follow-ups.
    Be concise and factual. Do not invent details that are not in the transcript.
    """

    static func summarize(transcript: String, title: String, apiKey: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        // Server-side fallback: if a safety classifier declines, the API retries on a fallback model.
        request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": systemPrompt,
            "fallbacks": "default",
            "messages": [[
                "role": "user",
                "content": "Meeting title: \(title)\n\n<transcript>\n\(transcript)\n</transcript>\n\nSummarize this meeting.",
            ]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let msg = (json["error"] as? [String: Any])?["message"] as? String
                ?? String(data: data, encoding: .utf8) ?? "Unknown error"
            throw AppError("Claude API error (\(status)): \(msg)")
        }

        if json["stop_reason"] as? String == "refusal" {
            throw AppError("Claude declined to summarize this transcript.")
        }

        let blocks = json["content"] as? [[String: Any]] ?? []
        let text = blocks
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
        guard !text.isEmpty else { throw AppError("Claude returned an empty summary.") }
        return text
    }
}

/// Stores the Anthropic API key in the macOS Keychain.
enum Keychain {
    private static let service = "local.meetingscribe.anthropic"
    private static let account = "api-key"

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
        }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !key.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

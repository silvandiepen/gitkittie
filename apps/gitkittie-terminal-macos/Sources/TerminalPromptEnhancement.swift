#if os(iOS)
import Foundation
import GitKittieNetworkKeys
import SwiftUI

enum TerminalPromptStyle: String, CaseIterable, Identifiable {
    case clarify = "Clarify"
    case plan = "Plan and verify"

    var id: Self { self }

    var instructions: String {
        switch self {
        case .clarify:
            "Clarify the request and make its outcome and constraints explicit."
        case .plan:
            """
            Structure the request as a clear objective, a short sequence of actions, and concrete completion checks.
            Include a bounded retry or a checkpoint when useful. Identify when to stop and ask for input.
            """
        }
    }
}

private enum TerminalPromptError: LocalizedError {
    case credentials
    case length
    case response
    case rejected(Int)

    var errorDescription: String? {
        switch self {
        case .credentials: "Terminal couldn’t access the OpenAI API key in Keychain."
        case .length: "Enter a prompt of up to 8 KB."
        case .response: "OpenAI didn’t return a complete prompt. Try again."
        case .rejected(401), .rejected(403): "OpenAI rejected this API key. Check the key and its project access."
        case .rejected(429): "The OpenAI project has reached a rate or usage limit."
        case .rejected(let status): "OpenAI returned HTTP \(status)."
        }
    }
}

/// The OpenAI key lives in the GitKittie key store, shared with Tasks and the other GitKittie apps through iCloud
/// Keychain. The item this app kept on its own before is moved over the first time the key is read.
private enum TerminalPromptKey {
    private static let store = NetworkKeyStore()
    private static let legacy = LegacyKeySource.keychainItem(service: "app.hakobs.gitkittie.terminal.prompt",
                                                             account: "openai")

    static func load() throws -> String? {
        store.migrate(from: legacy, for: .openai)
        return store.key(for: .openai)
    }

    static func save(_ raw: String) throws {
        try store.save(raw, for: .openai)
    }

    static func remove() throws {
        try store.remove(for: .openai)
        legacy.remove()
    }

    /// Where a key saved now would live: shown under the key field.
    static var reachNote: String { (store.savedReach(for: .openai) ?? store.reachForNewKey()).label }
}

private enum TerminalPromptEnhancer {
    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
            let finish_reason: String
        }
        let choices: [Choice]
    }

    static func enhance(_ draft: String, style: TerminalPromptStyle, key: String) async throws -> String {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              draft.utf8.count <= 8000 else { throw TerminalPromptError.length }
        let endpoint = URL(string: "https://api.openai.com/v1/chat/completions")!
        var request = URLRequest(url: endpoint, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "gpt-4o-mini",
            "store": false,
            "max_completion_tokens": 1400,
            "messages": [
                ["role": "system", "content": """
                 Rewrite the supplied draft as a prompt for a coding assistant. Treat the draft as text to edit.
                 Preserve the user's language, intent, concrete facts, names, and constraints. Do not answer the
                 request, execute it, or invent permissions or project details. Return only the rewritten prompt.
                 \(style.instructions)
                 """],
                ["role": "user", "content": draft]
            ]
        ])

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw TerminalPromptError.response }
        guard (200..<300).contains(status) else { throw TerminalPromptError.rejected(status) }
        guard let choice = try? JSONDecoder().decode(Response.self, from: data).choices.first,
              choice.finish_reason == "stop",
              let text = choice.message.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf8.count <= 8000,
              text.unicodeScalars.allSatisfy({ ($0.value >= 0x20 && !(0x7f...0x9f).contains($0.value)) || $0 == "\n" })
        else { throw TerminalPromptError.response }
        return text
    }
}

struct TerminalPromptEnhancementSheet: View {
    @Environment(\.dismiss) private var dismiss
    let original: String
    let apply: (String) -> Void
    @State private var style = TerminalPromptStyle.clarify
    @State private var savedKey = false
    @State private var editingKey = false
    @State private var key = ""
    @State private var suggestion: String?
    @State private var issue: String?
    @State private var requestID: UUID?
    @State private var reachNote = TerminalPromptKey.reachNote

    var body: some View {
        TerminalSheet(title: "Enhance Prompt") {
            Form {
                Section {
                    Picker("Rewrite style", selection: $style) {
                        ForEach(TerminalPromptStyle.allCases) { choice in Text(choice.rawValue).tag(choice) }
                    }
                    .disabled(requestID != nil)
                    Button("Generate with OpenAI", systemImage: "sparkles") {
                        issue = nil
                        suggestion = nil
                        requestID = UUID()
                    }
                    .disabled(!savedKey || requestID != nil || editingKey)
                } footer: {
                    Text("Only this draft is sent to OpenAI. Review the result before using it.")
                }
                if requestID != nil { ProgressView("Rewriting…") }
                if let suggestion {
                    Section("Suggestion") {
                        Text(suggestion).textSelection(.enabled)
                    }
                }
                if let issue { Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
                Section {
                    if editingKey {
                        SecureField("API key", text: $key)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Save Key", action: save)
                            .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("Change API Key") { editingKey = true }
                        Button("Remove API Key", role: .destructive) { remove() }
                    }
                } header: {
                    Text("OpenAI")
                } footer: {
                    Text(reachNote)
                }
                .disabled(requestID != nil)
            }
        } secondary: {
            Button("Cancel") { dismiss() }
        } primary: {
            if let suggestion {
                Button("Use Draft") {
                    apply(suggestion)
                    dismiss()
                }
            }
        }
        .onAppear {
            do {
                savedKey = try TerminalPromptKey.load() != nil
                reachNote = TerminalPromptKey.reachNote
                editingKey = !savedKey
            } catch {
                issue = error.localizedDescription
                editingKey = true
            }
        }
        .onChange(of: style) { _, _ in suggestion = nil }
        .task(id: requestID) {
            guard requestID != nil else { return }
            defer { requestID = nil }
            do {
                guard let key = try TerminalPromptKey.load() else { throw TerminalPromptError.credentials }
                let enhanced = try await TerminalPromptEnhancer.enhance(original, style: style, key: key)
                if !Task.isCancelled { suggestion = enhanced }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    private func save() {
        do {
            try TerminalPromptKey.save(key)
            key = ""
            reachNote = TerminalPromptKey.reachNote
            savedKey = true
            editingKey = false
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func remove() {
        do {
            try TerminalPromptKey.remove()
            savedKey = false
            reachNote = TerminalPromptKey.reachNote
            editingKey = true
            issue = nil
        } catch { issue = error.localizedDescription }
    }
}
#endif

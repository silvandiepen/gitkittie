#if os(iOS)
import Foundation
import Security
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

private enum TerminalPromptKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.hakobs.gitkittie.terminal.prompt",
        kSecAttrAccount as String: "openai"
    ]

    static func load() throws -> String? {
        var result: CFTypeRef?
        let request = query.merging([kSecReturnData as String: true]) { _, new in new }
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else { throw TerminalPromptError.credentials }
        return key
    }

    static func save(_ raw: String) throws {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 512, key.unicodeScalars.allSatisfy({
            (0x21...0x7e).contains($0.value)
        }) else { throw TerminalPromptError.credentials }
        let values = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw TerminalPromptError.credentials }
        let item = query.merging(values) { _, new in new }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw TerminalPromptError.credentials }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TerminalPromptError.credentials }
    }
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

    var body: some View {
        TerminalSheet(title: "Enhance Prompt") {
            Form {
                Group {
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
                    Section("OpenAI") {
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
                    }
                    .disabled(requestID != nil)
                }.mobileTerminalRows()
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
            savedKey = true
            editingKey = false
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func remove() {
        do {
            try TerminalPromptKey.remove()
            savedKey = false
            editingKey = true
            issue = nil
        } catch { issue = error.localizedDescription }
    }
}
#endif

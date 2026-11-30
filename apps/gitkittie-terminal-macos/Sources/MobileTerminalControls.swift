#if os(iOS)
import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable final class MobileTerminalInput {
    @ObservationIgnored private weak var terminal: RemoteTerminalView?
    private(set) var keyboardVisible = false

    func bind(_ terminal: RemoteTerminalView) {
        self.terminal = terminal
        terminal.inputAccessoryView = nil
        terminal.inputView = keyboardVisible ? nil : UIView(frame: .zero)
    }

    func toggleKeyboard() {
        guard let terminal else { return }
        keyboardVisible.toggle()
        terminal.inputView = keyboardVisible ? nil : UIView(frame: .zero)
        if terminal.isFirstResponder { terminal.reloadInputViews() }
        else { terminal.becomeFirstResponder() }
    }

    func send(_ key: String) { terminal?.send(data: Array(key.utf8)[...]) }

    func arrow(_ direction: String) {
        let prefix = terminal?.getTerminal().applicationCursor == true ? "\u{1b}O" : "\u{1b}["
        send(prefix + direction)
    }

    func paste(_ text: String) { terminal?.sendPaste(text) }

    var supportsMultilinePaste: Bool { terminal?.getTerminal().bracketedPasteMode == true }

    func draftPayload(_ text: String, submit: Bool, native: Bool) throws -> Data {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty, normalized.utf8.count <= 8000 else { throw TerminalDraftError.length }
        guard normalized.unicodeScalars.allSatisfy({
            ($0.value >= 0x20 && !(0x7f...0x9f).contains($0.value)) || $0 == "\n"
        }) else { throw TerminalDraftError.controlCharacters }

        let bracketed = !native && supportsMultilinePaste
        guard bracketed || !normalized.contains("\n") else { throw TerminalDraftError.multiline }
        let paste = bracketed ? "\u{1b}[200~\(normalized)\u{1b}[201~" : normalized
        return Data((paste + (submit ? "\r" : "")).utf8)
    }
}

struct MobileTerminalControls: View {
    let input: MobileTerminalInput
    let canType: Bool
    let hasDraft: Bool
    let compose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: compose) {
                Label(hasDraft ? "Draft" : "Compose", systemImage: "square.and.pencil")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 4)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .tint(.cyan)
            .accessibilityIdentifier("terminal-compose")
            Spacer(minLength: 4)
            if canType { directKeys }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .background(MobileTerminalTheme.surface)
        .overlay(alignment: .top) { Rectangle().fill(MobileTerminalTheme.line).frame(height: 1) }
    }

    private var directKeys: some View {
        HStack(spacing: 0) {
            key(input.keyboardVisible ? "Hide Keyboard" : "Show Keyboard",
                icon: input.keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard", action: input.toggleKeyboard)
            Menu {
                Button("Return") { input.send("\r") }
                Button("Escape") { input.send("\u{1b}") }
                Button("Tab") { input.send("\t") }
                Button("Control-C") { input.send("\u{3}") }
                Button("Control-D") { input.send("\u{4}") }
                Menu("Arrow Keys") {
                    Button("Up") { input.arrow("A") }
                    Button("Down") { input.arrow("B") }
                    Button("Left") { input.arrow("D") }
                    Button("Right") { input.arrow("C") }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Terminal Keys")
        }
    }

    private func key(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}
enum TerminalDraftError: LocalizedError {
    case length
    case controlCharacters
    case multiline
    case delivery

    var errorDescription: String? {
        switch self {
        case .length:
            "Enter up to 8 KB of text at a time."
        case .controlCharacters:
            "Remove tabs and other control characters, or use the live keyboard."
        case .multiline:
            "This terminal mode accepts one line at a time. Send one line or use the live keyboard."
        case .delivery:
            "Delivery couldn’t be confirmed. Check the terminal output before retrying."
        }
    }
}

struct MobileTerminalComposer: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var sending = false
    @State private var issue: String?
    @State private var enhancing = false

    let sessionName: String
    let signIn: Bool
    let inputStatus: String
    let canType: Bool
    let takeControl: (() -> Void)?
    @Binding var draft: String
    let send: (String, Bool) async throws -> Void

    private var canSend: Bool { canType && !draft.isEmpty && !sending }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        summary
                        Spacer(minLength: 4)
                        if let takeControl {
                            Button("Take Control", action: takeControl)
                                .buttonStyle(.bordered)
                                .disabled(sending)
                        }
                    }
                    editor
                    if !signIn {
                        Button("Enhance Prompt", systemImage: "sparkles") {
                            focused = false
                            enhancing = true
                        }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    actions
                    Text("Insert leaves text at the cursor. Send also presses Return.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(MobileTerminalTheme.background)
            .navigationTitle("Compose")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .disabled(sending)
                }
            }
            .interactiveDismissDisabled(sending)
            .sheet(isPresented: $enhancing) {
                TerminalPromptEnhancementSheet(original: draft) { draft = $0 }
            }
            .onAppear { focused = true }
            .onChange(of: draft) { _, _ in issue = nil }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(sessionName, systemImage: "terminal")
                .font(.headline)
                .lineLimit(1)
            Text(inputStatus)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var editor: some View {
        TextField(signIn ? "Paste or type your sign-in reply" : "Type a command or prompt", text: $draft, axis: .vertical)
            .font(.system(.body, design: .monospaced))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .lineLimit(4...9)
            .padding(12)
            .background(MobileTerminalTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .focused($focused)
            .accessibilityIdentifier("terminal-draft")
            .disabled(sending)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            PasteButton(payloadType: String.self) { items in
                if let text = items.first { draft += text }
            }
            .tint(.secondary)
            .disabled(sending)
            Spacer()
            Button("Insert") { deliver(submit: false) }
                .buttonStyle(.bordered)
                .disabled(!canSend)
            Button("Send", systemImage: "arrow.up") { deliver(submit: true) }
                .buttonStyle(.borderedProminent)
                .disabled(!canSend)
        }
    }

    private func deliver(submit: Bool) {
        guard canSend else { return }
        sending = true
        issue = nil
        let text = draft
        Task {
            defer { sending = false }
            do {
                try await send(text, submit)
                if draft == text { draft = "" }
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
#endif

#if os(iOS)
import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable final class MobileTerminalInput {
    @ObservationIgnored private weak var terminal: RemoteTerminalView?
    @ObservationIgnored private var choiceAgent: TerminalAgentName?
    @ObservationIgnored private var choiceRefresh: Task<Void, Never>?
    @ObservationIgnored private var submittedPrompt: TerminalChoicePrompt?
    private(set) var keyboardVisible = false
    private(set) var choicePrompt: TerminalChoicePrompt?

    func bind(_ terminal: RemoteTerminalView) {
        self.terminal = terminal
        choiceRefresh?.cancel()
        choiceRefresh = nil
        submittedPrompt = nil
        refreshChoices()
        terminal.inputAccessoryView = nil
        terminal.inputView = keyboardVisible ? nil : UIView(frame: .zero)
    }

    func enableChoices(for agent: TerminalAgentName?) {
        guard choiceAgent != agent else { return }
        choiceAgent = agent
        if agent != nil {
            refreshChoices()
        } else {
            choiceRefresh?.cancel()
            choiceRefresh = nil
            choicePrompt = nil
            submittedPrompt = nil
        }
    }

    func refreshChoices() {
        guard choiceAgent != nil, choiceRefresh == nil else { return }
        choiceRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self else { return }
            choiceRefresh = nil
            updateChoicePrompt()
        }
    }

    @discardableResult
    func choose(_ option: TerminalChoicePrompt.Option, in prompt: TerminalChoicePrompt) -> Bool {
        guard prompt.options.contains(option), isCurrent(prompt) else { return false }
        switch prompt.submission {
        case .number:
            sendChoice(String(option.id), for: prompt)
            return true
        case .confirmation:
            guard let selected = prompt.options.first(where: \.selected), selected.id != option.id else { return false }
            let delta = option.id - selected.id
            let prefix = terminal?.getTerminal().applicationCursor == true ? "\u{1b}O" : "\u{1b}["
            sendChoice(String(repeating: prefix + (delta > 0 ? "B" : "A"), count: abs(delta)), for: prompt)
            return false
        }
    }

    @discardableResult
    func confirm(_ prompt: TerminalChoicePrompt) -> Bool {
        guard prompt.submission == .confirmation, isCurrent(prompt) else { return false }
        sendChoice("\r", for: prompt)
        return true
    }

    private func isCurrent(_ prompt: TerminalChoicePrompt) -> Bool {
        guard choicePrompt == prompt, currentChoicePrompt() == prompt else {
            updateChoicePrompt()
            return false
        }
        return true
    }

    private func sendChoice(_ key: String, for prompt: TerminalChoicePrompt) {
        submittedPrompt = prompt
        choicePrompt = nil
        send(key)
    }

    private func updateChoicePrompt() {
        let prompt = currentChoicePrompt()
        if prompt != submittedPrompt { submittedPrompt = nil }
        let available = prompt == submittedPrompt ? nil : prompt
        if choicePrompt != available { choicePrompt = available }
    }

    private func currentChoicePrompt() -> TerminalChoicePrompt? {
        guard let choiceAgent, let view = terminal, !view.canScroll || view.scrollPosition == 1 else { return nil }
        let terminal = view.getTerminal()
        let lines = (0..<terminal.rows).map { terminal.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }
        return TerminalChoicePrompt.detect(in: lines, agent: choiceAgent)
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
        try TerminalDraftPayload.make(text, submit: submit, bracketed: !native && supportsMultilinePaste)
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
                MobileTerminalKeyActions(input: input)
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

private struct MobileTerminalKeyActions: View {
    let input: MobileTerminalInput

    var body: some View {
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
    }
}

struct MobileTerminalChoices: View {
    let prompt: TerminalChoicePrompt
    let choose: (TerminalChoicePrompt.Option) -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(prompt.question)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(prompt.progress)
            ForEach(prompt.options) { option in
                Button {
                    choose(option)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text(option.id.formatted()).monospacedDigit().foregroundStyle(.secondary)
                        Text(verbatim: option.label)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if option.selected {
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(minHeight: 44)
                    .background(MobileTerminalTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityHint(prompt.submission == .number ? "Submit this answer" : "Select this option")
                .accessibilityIdentifier("terminal-choice-\(option.id)")
            }
            if prompt.submission == .confirmation {
                Button("Confirm Selection", action: confirm)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("terminal-choice-confirm")
            }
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
    let input: MobileTerminalInput
    let takeControl: (() -> Void)?
    @Binding var draft: String
    let send: (String, Bool) async throws -> Void

    private var canSend: Bool { canType && !draft.isEmpty && !sending }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        summary
                        Spacer(minLength: 4)
                        if let takeControl {
                            Button("Take Control", action: takeControl)
                                .buttonStyle(.bordered)
                                .disabled(sending)
                        }
                    }
                    if canType, let prompt = input.choicePrompt {
                        MobileTerminalChoices(prompt: prompt) { option in
                            if input.choose(option, in: prompt) { dismiss() }
                        } confirm: {
                            if input.confirm(prompt) { dismiss() }
                        }
                    }
                    editor
                    HStack(spacing: 12) {
                        PasteButton(payloadType: String.self) { items in
                            if let text = items.first { draft += text }
                        }
                        .tint(.secondary)
                        .disabled(sending)
                        if !signIn {
                            Button("Enhance", systemImage: "sparkles") {
                                focused = false
                                enhancing = true
                            }
                            .buttonStyle(.bordered)
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
                        }
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(16)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { actions }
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
            .lineLimit(3...7)
            .padding(12)
            .background(MobileTerminalTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .focused($focused)
            .accessibilityIdentifier("terminal-draft")
            .disabled(sending)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Menu {
                MobileTerminalKeyActions(input: input)
            } label: {
                Label("Keys", systemImage: "keyboard")
            }
            .disabled(!canType || sending)
            Spacer()
            Button("Insert") { deliver(submit: false) }
                .buttonStyle(.bordered)
                .disabled(!canSend)
                .accessibilityHint("Insert text at the terminal cursor")
            Button("Send", systemImage: "arrow.up") { deliver(submit: true) }
                .buttonStyle(.borderedProminent)
                .disabled(!canSend)
                .accessibilityHint("Insert text and press Return")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
        .background(MobileTerminalTheme.surface)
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

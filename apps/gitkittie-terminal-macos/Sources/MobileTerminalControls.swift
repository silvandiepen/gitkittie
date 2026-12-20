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
    /// Opens the image picker; nil when this session cannot take an image now (no control, an upload running).
    var addImage: (() -> Void)? = nil
    let compose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: compose) {
                Label(hasDraft ? "Draft" : "Compose", systemImage: hasDraft ? "doc.text" : "square.and.pencil")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: MobileBarButtonStyle.height)
            }
            .buttonStyle(MobileBarButtonStyle(prominent: true))
            .accessibilityIdentifier("terminal-compose")
            Spacer(minLength: 0)
            if let addImage {
                key("Add Image", icon: "photo.badge.plus", action: addImage)
                    .accessibilityIdentifier("terminal-add-image")
            }
            if canType { directKeys }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(MobileTerminalTheme.surface)
        .overlay(alignment: .top) { Rectangle().fill(MobileTerminalTheme.line).frame(height: 1) }
    }

    private var directKeys: some View {
        HStack(spacing: 6) {
            key("Escape", icon: "escape") { input.send("\u{1b}") }
            key(input.keyboardVisible ? "Hide Keyboard" : "Show Keyboard",
                icon: input.keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard", action: input.toggleKeyboard)
            MobileKeyPaletteButton(input: input)
        }
    }

    private func key(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .frame(width: MobileBarButtonStyle.width, height: MobileBarButtonStyle.height)
        }
        .buttonStyle(MobileBarButtonStyle())
        .accessibilityLabel(title)
    }
}

/// The look of a button in the bar under the terminal: a raised rounded key in the accent colour that sinks and
/// brightens while pressed and gives a light tap. `prominent` is the filled one (Compose). The touch area stays
/// 44 points high, as the bar's buttons are used with a thumb.
struct MobileBarButtonStyle: ButtonStyle {
    static let width: CGFloat = 44
    static let height: CGFloat = 38
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        MobileBarKey(pressed: configuration.isPressed, prominent: prominent) { configuration.label }
            .sensoryFeedback(.impact(weight: .light), trigger: configuration.isPressed) { _, pressed in pressed }
    }
}

/// The key surface shared by the bar's buttons and the palette trigger, which is a gesture, not a Button.
struct MobileBarKey<Content: View>: View {
    var pressed = false
    var prominent = false
    var active = false
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .foregroundStyle(prominent ? MobileTerminalTheme.background : MobileTerminalTheme.accent)
            .background {
                shape.fill(fill)
                    .overlay { shape.strokeBorder(Color.white.opacity(prominent ? 0 : 0.08), lineWidth: 0.5) }
            }
            .contentShape(shape.inset(by: -3))
            .scaleEffect(pressed && !reduceMotion ? 0.94 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
    }

    private var fill: Color {
        if prominent { return MobileTerminalTheme.accent.opacity(pressed ? 0.75 : 1) }
        if active || pressed { return MobileTerminalTheme.accent.opacity(0.22) }
        return Color.white.opacity(0.07)
    }
}

/// One key the palette can send, with the bytes and the name VoiceOver speaks.
struct MobileKey: Identifiable, Equatable {
    enum Payload: Equatable {
        case bytes(String)
        /// An unmodified arrow: "A" up, "B" down, "C" right, "D" left; the prefix follows the terminal's cursor mode.
        case arrow(String)
    }

    let id: String
    let label: String
    let spoken: String
    let payload: Payload
    var symbol: String? = nil

    static let escape = MobileKey(id: "esc", label: "Esc", spoken: "Escape", payload: .bytes("\u{1b}"))
    static let tab = MobileKey(id: "tab", label: "Tab", spoken: "Tab", payload: .bytes("\t"))
    /// Cycles Claude Code's permission mode.
    static let shiftTab = MobileKey(id: "shift-tab", label: "⇧Tab", spoken: "Shift-Tab", payload: .bytes("\u{1b}[Z"))
    static let controlC = MobileKey(id: "ctrl-c", label: "⌃C", spoken: "Control-C", payload: .bytes("\u{3}"))
    static let controlD = MobileKey(id: "ctrl-d", label: "⌃D", spoken: "Control-D", payload: .bytes("\u{4}"))
    static let returnKey = MobileKey(id: "return", label: "Return", spoken: "Return", payload: .bytes("\r"), symbol: "return")
    static let up = MobileKey(id: "up", label: "Up", spoken: "Up", payload: .arrow("A"), symbol: "arrow.up")
    static let down = MobileKey(id: "down", label: "Down", spoken: "Down", payload: .arrow("B"), symbol: "arrow.down")
    static let left = MobileKey(id: "left", label: "Left", spoken: "Left", payload: .arrow("D"), symbol: "arrow.left")
    static let right = MobileKey(id: "right", label: "Right", spoken: "Right", payload: .arrow("C"), symbol: "arrow.right")
    // xterm's modified arrows (CSI 1;2 for Shift). Codex switches between its prompt and its questions with Shift-Left/Right.
    static let shiftUp = MobileKey(id: "shift-up", label: "⇧↑", spoken: "Shift-Up", payload: .bytes("\u{1b}[1;2A"))
    static let shiftDown = MobileKey(id: "shift-down", label: "⇧↓", spoken: "Shift-Down", payload: .bytes("\u{1b}[1;2B"))
    static let shiftLeft = MobileKey(id: "shift-left", label: "⇧←", spoken: "Shift-Left", payload: .bytes("\u{1b}[1;2D"))
    static let shiftRight = MobileKey(id: "shift-right", label: "⇧→", spoken: "Shift-Right", payload: .bytes("\u{1b}[1;2C"))

    static let row: [MobileKey] = [.escape, .tab, .shiftTab, .controlC, .controlD, .returnKey]
    static let arrows: [MobileKey] = [.up, .left, .down, .right]
    static let shiftArrows: [MobileKey] = [.shiftUp, .shiftLeft, .shiftDown, .shiftRight]
    static let all: [MobileKey] = row + arrows + shiftArrows
}

extension MobileTerminalInput {
    func send(_ key: MobileKey) {
        switch key.payload {
        case .bytes(let bytes): send(bytes)
        case .arrow(let direction): arrow(direction)
        }
    }
}

private struct MobileKeyFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// The keys button. Press and hold opens a palette; slide onto a key (it lights up with a light tick) and lift to send it,
/// and the palette closes. A quick tap leaves the palette open as an ordinary one: tap a key, and it closes.
/// VoiceOver gets the same keys as actions on the button.
struct MobileKeyPaletteButton: View {
    let input: MobileTerminalInput

    @State private var visible = false
    @State private var sticky = false
    @State private var hover: String?
    @State private var frames: [String: CGRect] = [:]
    @State private var touch: (start: Date, origin: CGPoint, wasSticky: Bool)?
    @State private var moved = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let space = "terminal-key-palette"

    var body: some View {
        trigger
            .overlay(alignment: .bottomTrailing) {
                if visible {
                    palette
                        .offset(y: -52)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.92, anchor: .bottomTrailing).combined(with: .opacity))
                        .accessibilityHidden(!sticky)
                }
            }
            .coordinateSpace(name: Self.space)
            .onPreferenceChange(MobileKeyFrames.self) { frames = $0 }
    }

    private var trigger: some View {
        MobileBarKey(pressed: touch != nil, active: visible) {
            Image(systemName: visible ? "keyboard.fill" : "control")
                .font(.system(size: 17, weight: .medium))
                .frame(width: MobileBarButtonStyle.width, height: MobileBarButtonStyle.height)
        }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
                .onChanged(changed).onEnded(ended))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Terminal Keys")
            .accessibilityHint("Opens the key palette. The actions list every key.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { setVisible(!(visible && sticky), sticky: true) }
            .modifier(MobileKeyActions(keys: MobileKey.all) { send($0) })
            .accessibilityIdentifier("terminal-keys")
    }

    private var palette: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) { ForEach(MobileKey.row) { keyView($0, width: 46) } }
            HStack(alignment: .top, spacing: 14) {
                dpad("Arrows", up: .up, left: .left, down: .down, right: .right)
                dpad("Shift", up: .shiftUp, left: .shiftLeft, down: .shiftDown, right: .shiftRight)
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        .environment(\.colorScheme, .dark)
        .background {
            // Quick-tap mode: a tap anywhere else puts the palette away.
            if sticky {
                Color.clear.frame(width: 3000, height: 3000).contentShape(Rectangle())
                    .onTapGesture { setVisible(false, sticky: false) }
                    .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(sticky)
        .accessibilityElement(children: .contain)
    }

    private func dpad(_ title: String, up: MobileKey, left: MobileKey, down: MobileKey, right: MobileKey) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 4) { Color.clear.frame(width: 46, height: 46); keyView(up, width: 46); Color.clear.frame(width: 46, height: 46) }
            HStack(spacing: 4) { keyView(left, width: 46); keyView(down, width: 46); keyView(right, width: 46) }
        }
        .frame(maxWidth: .infinity)
    }

    private func keyView(_ key: MobileKey, width: CGFloat) -> some View {
        let lit = hover == key.id
        return Button { send(key) } label: {
            Group {
                if let symbol = key.symbol, key.id != "return" { Image(systemName: symbol) } else { Text(key.label) }
            }
            .font(.system(.callout, design: .rounded).weight(.semibold))
            .frame(width: width, height: 46)
            .background(lit ? Color.accentColor : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .foregroundStyle(lit ? Color.white : Color.primary)
            .scaleEffect(lit ? 1.08 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: lit)
        }
        .buttonStyle(.plain)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: MobileKeyFrames.self, value: [key.id: proxy.frame(in: .named(Self.space))])
            }
        }
        .accessibilityLabel(key.spoken)
        .accessibilityIdentifier("terminal-key-\(key.id)")
    }

    private func key(at point: CGPoint) -> MobileKey? {
        guard visible else { return nil }
        return MobileKey.all.first { key in frames[key.id].map { $0.insetBy(dx: -3, dy: -3).contains(point) } ?? false }
    }

    private func changed(_ value: DragGesture.Value) {
        if touch == nil {
            touch = (.now, value.location, sticky && visible)
            moved = false
            if !(sticky && visible) { setVisible(true, sticky: false) }
            UISelectionFeedbackGenerator().prepare()
        }
        guard let touch, !touch.wasSticky else { return }
        if hypot(value.location.x - touch.origin.x, value.location.y - touch.origin.y) > 10 { moved = true }
        let under = key(at: value.location)?.id
        if under != hover {
            hover = under
            if under != nil { UISelectionFeedbackGenerator().selectionChanged() }
        }
    }

    private func ended(_ value: DragGesture.Value) {
        defer { touch = nil; hover = nil; moved = false }
        guard let touch else { return }
        if touch.wasSticky {
            // A tap on the button while the palette is open puts it away.
            setVisible(false, sticky: false)
        } else if let key = key(at: value.location) {
            send(key)
        } else if !moved, Date.now.timeIntervalSince(touch.start) < 0.4 {
            setVisible(true, sticky: true)
        } else {
            setVisible(false, sticky: false)
        }
    }

    private func send(_ key: MobileKey) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        input.send(key)
        setVisible(false, sticky: false)
    }

    private func setVisible(_ show: Bool, sticky keep: Bool) {
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.25, bounce: 0.15)) {
            visible = show
            sticky = show && keep
        }
    }
}

/// Every key as a VoiceOver custom action, so the palette's gestures are never the only way in.
private struct MobileKeyActions: ViewModifier {
    let keys: [MobileKey]
    let send: (MobileKey) -> Void

    func body(content: Content) -> some View {
        keys.reduce(AnyView(content)) { view, key in
            AnyView(view.accessibilityAction(named: Text(key.spoken)) { send(key) })
        }
    }
}

private struct MobileTerminalKeyActions: View {
    let input: MobileTerminalInput

    var body: some View {
        ForEach(MobileKey.row) { key in
            Button(key.spoken) { input.send(key) }
        }
        Menu("Arrow Keys") {
            ForEach(MobileKey.arrows) { key in Button(key.spoken) { input.send(key) } }
        }
        Menu("Shift-Arrow Keys") {
            ForEach(MobileKey.shiftArrows) { key in Button(key.spoken) { input.send(key) } }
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
    @StateObject private var dictation = TerminalDictation()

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
                        if canType {
                            DictationButton(dictation: dictation, text: $draft, round: false)
                                .buttonStyle(.bordered)
                                .disabled(sending)
                        }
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
                    if let problem = dictation.issue {
                        Label(problem, systemImage: "mic.slash")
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
            .onDisappear { dictation.cancel() }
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
        dictation.cancel()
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

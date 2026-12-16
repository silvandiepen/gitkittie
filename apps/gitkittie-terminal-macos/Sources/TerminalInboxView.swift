import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The "Needs you" inbox: what waits on the person on every host, oldest first, then what is in progress, then a
/// collapsed list of what no longer needs them. Approvals and questions are answered here with the session's own
/// cards; a waiting agent gets a reply, optionally drafted by a small model on the host.
struct TerminalInboxView: View {
    let items: [TerminalInboxItem]
    let sources: [TerminalInboxSource]
    let model: TerminalInboxModel
    let open: (TerminalInboxItem) -> Void
    let restore: (TerminalInboxItem) -> Void
    /// Removes an interrupted session from the host's recoverable list.
    let forget: (TerminalInboxItem) -> Void
    /// A session as the host reports it after an answer; the browser shows it at once.
    let sessionChanged: (TerminalHost, TerminalSession) -> Void

    private struct Drafted: Equatable {
        let text: String
        /// The cost line under the draft: the API key's estimate, or the subscription it ran on.
        let label: String
    }

    private enum DraftState: Equatable {
        case loading
        case ready(Drafted)
        case failed(String)
    }

    @State private var selected: String?
    @State private var replies: [String: String] = [:]
    @State private var drafts: [String: DraftState] = [:]
    @State private var sending: Set<String> = []
    @State private var problems: [String: String] = [:]
    @State private var approvalModels: [String: TerminalApprovalModel] = [:]
    @State private var questionModels: [String: TerminalQuestionsModel] = [:]
    @State private var showingHandled = false
    @State private var showingDraftSettings = false
    @State private var hasKey = TerminalAnthropicKey.isSaved
    @AppStorage(TerminalDraftModel.preferenceKey) private var draftModelID = TerminalDraftModel.standard.rawValue
    @FocusState private var listFocused: Bool
    @FocusState private var replyFocus: String?

    private var visible: [TerminalInboxItem] { TerminalInbox.sorted(model.visible(items)) }
    private var needsYou: [TerminalInboxItem] { visible.filter { $0.tier == .needsYou } }
    private var inProgress: [TerminalInboxItem] { visible.filter { $0.tier == .inProgress } }
    private var handled: [TerminalInboxItem] { visible.filter { $0.tier == .handled } }
    /// The order arrow keys move through.
    private var selectable: [TerminalInboxItem] { needsYou + inProgress }
    private var selectedItem: TerminalInboxItem? { selectable.first { $0.id == selected } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    header
                    if needsYou.isEmpty {
                        emptyState
                    } else {
                        ForEach(needsYou) { item in card(item) }
                    }
                    if !inProgress.isEmpty {
                        sectionTitle("In progress", count: inProgress.count)
                        ForEach(inProgress) { item in compactRow(item) }
                    }
                    handledSection
                }
                .padding(16)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: selected) { _, id in
                if let id { withAnimation(.snappy) { proxy.scrollTo(id, anchor: .center) } }
            }
        }
        .overlay(alignment: .bottom) { undoToast }
        .sheet(isPresented: $showingDraftSettings, onDismiss: { hasKey = TerminalAnthropicKey.isSaved }) {
            TerminalDraftSettingsSheet()
        }
        .navigationTitle("Needs you")
        .accessibilityIdentifier("terminal-inbox")
        .onAppear { if selected == nil { selected = selectable.first?.id } }
        .onChange(of: selectable.map(\.id)) { _, ids in
            if selected == nil || !ids.contains(selected ?? "") { selected = ids.first }
        }
        #if os(macOS)
        .focusable()
        .focused($listFocused)
        .focusEffectDisabled()
        .onAppear { listFocused = true }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.return) { act { open($0) } }
        .onKeyPress(characters: CharacterSet(charactersIn: "elrzd1"), phases: .down) { press in
            guard press.modifiers.intersection([.command, .control, .option]).isEmpty, !Self.textFieldHasFocus else { return .ignored }
            switch press.characters {
            case "e": return act { model.markDone($0) }
            case "l": return act { model.snooze($0) }
            case "r": return act { replyFocus = $0.id }
            case "d": return act { startDraft($0) }
            case "1": return act { sendReply($0) }
            case "z":
                guard model.undoNotice != nil else { return .ignored }
                model.undo()
                return .handled
            default: return .ignored
            }
        }
        #endif
    }

    #if os(macOS)
    /// Keys typed into any field (the reply, a question's answer, a note) are the field's, never a shortcut.
    private static var textFieldHasFocus: Bool { NSApp.keyWindow?.firstResponder is NSText }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !Self.textFieldHasFocus, !selectable.isEmpty else { return .ignored }
        let index = selectable.firstIndex { $0.id == selected } ?? (step > 0 ? -1 : selectable.count)
        selected = selectable[min(max(index + step, 0), selectable.count - 1)].id
        return .handled
    }

    private func act(_ action: (TerminalInboxItem) -> Void) -> KeyPress.Result {
        guard !Self.textFieldHasFocus, let item = selectedItem else { return .ignored }
        action(item)
        return .handled
    }
    #endif

    // MARK: Sections

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Needs you").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if !needsYou.isEmpty {
                Text(needsYou.count.formatted())
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Color.orange.opacity(0.18), in: Capsule())
            }
            Spacer()
            if needsYou.contains(where: \.canMark) {
                Button("Clear All") { model.markAllDone(needsYou) }
                    .buttonStyle(.borderless).font(.callout)
                    .accessibilityIdentifier("terminal-inbox-clear-all")
                    #if os(macOS)
                    .help("Mark every item done")
                    #endif
            }
            Button("Draft Settings", systemImage: "gearshape") { showingDraftSettings = true }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .accessibilityIdentifier("terminal-inbox-draft-settings")
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .onTapGesture { model.error = nil }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Nothing needs you").font(.headline)
            Text("Approvals, questions, replies, limits and interrupted sessions from every host show up here.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).font(.headline)
            Text(count.formatted()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.top, 6).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var handledSection: some View {
        let recent = model.resolved
        if !handled.isEmpty || !recent.isEmpty {
            DisclosureGroup(isExpanded: $showingHandled) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(recent) { entry in
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark").foregroundStyle(.secondary).frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.sessionName).font(.subheadline)
                                Text("\(entry.reason) · \(entry.hostName)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(entry.at, style: .relative).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(handled) { item in compactRow(item) }
                }
                .padding(.top, 6)
            } label: {
                sectionTitle("Handled", count: handled.count + recent.count)
            }
            .accessibilityIdentifier("terminal-inbox-handled")
        }
    }

    // MARK: Rows

    private func compactRow(_ item: TerminalInboxItem) -> some View {
        Button { selected = item.id; open(item) } label: {
            HStack(spacing: 10) {
                Image(systemName: item.kind.icon).foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.sessionName).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text("\(item.reason) · \(item.host.name)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 4)
                if let since = item.since { Text(since, style: .relative).font(.caption).foregroundStyle(.secondary) }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected == item.id ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(item.id)
        .accessibilityIdentifier("terminal-inbox-row")
    }

    private func card(_ item: TerminalInboxItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader(item)
            cardBody(item)
            if let problem = problems[item.id] {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions(item)
        }
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected == item.id ? Color.accentColor : Color.clear, lineWidth: 2)
        }
        .contentShape(Rectangle())
        // Alongside the card's own buttons, never instead of them: a tap on Done or Later must still reach the button.
        .simultaneousGesture(TapGesture().onEnded { selected = item.id })
        #if os(iOS)
        .swipeToMark(enabled: item.canMark, later: { model.snooze(item) }, done: { model.markDone(item) })
        #endif
        .id(item.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-inbox-item")
    }

    private func cardHeader(_ item: TerminalInboxItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.kind.icon).foregroundStyle(.orange).frame(width: 22).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.reason).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if let agent = item.agent { TerminalAgentMark(name: agent, size: 14) }
                    Text("\(item.sessionName) · \(item.host.name)").lineLimit(1)
                    if let since = item.since {
                        Text("·")
                        Text("waiting ") + Text(since, style: .relative)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func cardBody(_ item: TerminalInboxItem) -> some View {
        let unavailable = item.reachable ? nil : "This session can’t be reached right now."
        switch item.kind {
        case .approval:
            if let session = item.session, let approval = session.pending_approval {
                let state = approvalModel(item)
                TerminalApprovalCard(approval: approval, model: state, unavailable: unavailable, outcome: state.outcome) { choice, note in
                    answer(item, session: session, approval: approval, choice: choice, note: note)
                }
            }
        case .question:
            if let session = item.session, let asked = session.pending_questions {
                let state = questionModel(item)
                TerminalQuestionsCard(questions: asked, model: state, unavailable: unavailable, outcome: state.outcome) { action in
                    answerQuestions(item, session: session, asked: asked, action: action)
                }
                draftRow(item, text: Bindable(state).text)
            }
        case .waiting:
            replyRow(item, unavailable: unavailable)
        case .error:
            Text("The session ended when its host restarted and has not been brought back.")
                .font(.caption).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private func approvalModel(_ item: TerminalInboxItem) -> TerminalApprovalModel {
        if let existing = approvalModels[item.id] { return existing }
        let created = TerminalApprovalModel()
        DispatchQueue.main.async { approvalModels[item.id] = created }
        return created
    }

    private func questionModel(_ item: TerminalInboxItem) -> TerminalQuestionsModel {
        if let existing = questionModels[item.id] { return existing }
        let created = TerminalQuestionsModel()
        DispatchQueue.main.async { questionModels[item.id] = created }
        return created
    }

    // MARK: Reply and draft

    private func replyRow(_ item: TerminalInboxItem, unavailable: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Reply to \(item.agent?.label ?? "the agent")", text: Binding(
                    get: { replies[item.id] ?? "" }, set: { replies[item.id] = $0 }), axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .focused($replyFocus, equals: item.id)
                    .onSubmit { sendReply(item) }
                    .accessibilityIdentifier("terminal-inbox-reply")
                Button("Send") { sendReply(item) }
                    .buttonStyle(.borderedProminent)
                    .disabled(sending.contains(item.id) || unavailable != nil || (replies[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("terminal-inbox-send")
                    #if os(macOS)
                    .help("Send the reply (1)")
                    #endif
            }
            draftRow(item, text: Binding(get: { replies[item.id] ?? "" }, set: { replies[item.id] = $0 }))
        }
    }

    /// The Draft button and its cost label. A draft fills the editable text; nothing is sent until the person sends.
    private func draftRow(_ item: TerminalInboxItem, text: Binding<String>) -> some View {
        HStack(spacing: 8) {
            switch drafts[item.id] {
            case .loading:
                ProgressView().controlSize(.small)
                Text("Drafting…").font(.caption).foregroundStyle(.secondary)
            case .ready(let drafted):
                Button("Draft again") { startDraft(item) }.font(.caption)
                Text(drafted.label).font(.caption2).foregroundStyle(.secondary)
            case .failed(let message):
                Button("Try again") { startDraft(item) }.font(.caption)
                Text(message).font(.caption2).foregroundStyle(.orange).lineLimit(3)
            case nil:
                Button("Draft a reply", systemImage: "wand.and.stars") { startDraft(item) }
                    .font(.caption)
                    .disabled(!item.reachable)
                    .accessibilityIdentifier("terminal-inbox-draft")
                    #if os(macOS)
                    .help("Draft a reply with a small model (D)")
                    #endif
                Text(hasKey ? "API key · ~$0.01"
                     : "Uses a little of this session’s \(item.agent?.label ?? "agent") subscription. Add an API key in Draft Settings to pay with that instead.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .onChange(of: drafts[item.id]) { _, state in
            if case .ready(let drafted) = state { text.wrappedValue = drafted.text }
        }
    }

    /// With an API key the app drafts it itself from the session's last turns (the host only reads its transcript);
    /// without one the host runs the agent CLI on the session's own subscription.
    private func startDraft(_ item: TerminalInboxItem) {
        guard item.kind.canDraft, let session = item.session, drafts[item.id] != .loading else { return }
        drafts[item.id] = .loading
        Task { @MainActor in
            do {
                if let key = TerminalAnthropicKey.load() {
                    let context = try await TerminalHTTP.inboxContext(for: session, on: item.host)
                    let result = try await TerminalAnthropicDraft.draft(turns: context.messages, waitingFor: item.reason,
                                                                        key: key, model: .chosen)
                    drafts[item.id] = .ready(Drafted(
                        text: result.text,
                        label: "API key · \(result.costLabel)" + (result.cutOff ? " · cut off at the length limit" : "")))
                } else {
                    let draft = try await TerminalHTTP.draftReply(for: session, on: item.host)
                    drafts[item.id] = .ready(Drafted(
                        text: draft.draft,
                        label: "Uses \(draft.account) subscription" + (draft.same_agent ? "" : " (Claude, this is a Codex session)")
                            + "; it used tokens there."))
                }
            } catch {
                drafts[item.id] = .failed(error.localizedDescription)
            }
        }
    }

    private func sendReply(_ item: TerminalInboxItem) {
        guard let session = item.session, !sending.contains(item.id) else { return }
        if item.kind == .question {
            guard let asked = session.pending_questions, asked.isOpen else {
                problems[item.id] = "Open the question first, then send the draft."
                return
            }
            let text = (questionModels[item.id]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { answerQuestions(item, session: session, asked: asked, action: .text(text)) }
            return
        }
        let text = (replies[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard item.kind == .waiting, !text.isEmpty else { return }
        sending.insert(item.id)
        problems[item.id] = nil
        Task { @MainActor in
            defer { sending.remove(item.id) }
            do {
                try await TerminalInboxActions.send(text, to: session, on: item.host)
                replies[item.id] = ""
                drafts[item.id] = nil
            } catch {
                problems[item.id] = error.localizedDescription
            }
        }
    }

    // MARK: Answers

    private func answer(_ item: TerminalInboxItem, session: TerminalSession, approval: TerminalApproval,
                        choice: TerminalApproval.Choice, note: String?) {
        let state = approvalModel(item)
        guard state.busy == nil else { return }
        state.error = nil
        state.busy = choice.id
        Task { @MainActor in
            defer { state.busy = nil }
            do {
                let updated = try await TerminalInboxActions.answerApproval(session, on: item.host, approval: approval,
                                                                            choice: choice, note: note)
                state.outcome = choice.kind == "deny" ? .declined : .approved
                state.noting = false
                state.note = ""
                sessionChanged(item.host, updated)
            } catch {
                state.error = error.localizedDescription
            }
        }
    }

    private func answerQuestions(_ item: TerminalInboxItem, session: TerminalSession, asked: TerminalQuestions,
                                 action: TerminalQuestionsCard.Action) {
        let state = questionModel(item)
        guard state.busy == nil else { return }
        state.error = nil
        state.busy = asked.id
        Task { @MainActor in
            defer { state.busy = nil }
            do {
                let updated = try await TerminalInboxActions.answerQuestions(session, on: item.host, questions: asked, action: action)
                switch action {
                case .skip: state.outcome = updated.pending_questions == nil ? .skipped : nil
                case .option, .text: state.outcome = updated.pending_questions == nil ? .answered : nil
                default: state.outcome = nil
                }
                state.text = ""
                drafts[item.id] = nil
                sessionChanged(item.host, updated)
            } catch {
                state.error = error.localizedDescription
            }
        }
    }

    // MARK: Actions

    private func actions(_ item: TerminalInboxItem) -> some View {
        HStack(spacing: 6) {
            if item.kind == .error {
                Button("Restore…", systemImage: "arrow.counterclockwise") { restore(item) }
                    .buttonStyle(.borderedProminent)
                Button("Forget", systemImage: "trash") { forget(item) }
                    .accessibilityIdentifier("terminal-inbox-forget")
                    #if os(macOS)
                    .help("Remove from the recoverable sessions without restoring")
                    #endif
            } else {
                Button("Open", systemImage: "arrow.up.right.square") { open(item) }
                    .accessibilityIdentifier("terminal-inbox-open")
            }
            Spacer(minLength: 0)
            Menu {
                Button("Turn into Card", systemImage: "rectangle.stack.badge.plus") { makeCard(item) }
                handoverMenu(item)
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("terminal-inbox-more")
            Button("Later", systemImage: "clock") { model.snooze(item) }
                .disabled(!item.canMark)
                .accessibilityIdentifier("terminal-inbox-later")
                #if os(macOS)
                .help("Back tomorrow at 8:00 (L)")
                #endif
            Button("Done", systemImage: "checkmark") { model.markDone(item) }
                .disabled(!item.canMark)
                .accessibilityIdentifier("terminal-inbox-done")
                #if os(macOS)
                .help("Mark done (E)")
                #endif
        }
        .labelStyle(.titleAndIcon)
        .font(.callout)
    }

    @ViewBuilder private func handoverMenu(_ item: TerminalInboxItem) -> some View {
        let targets = item.session == nil ? [] : TerminalInboxActions.handoverTargets(for: item, among: sources)
        Menu("Hand Over to…", systemImage: "arrowshape.turn.up.right") {
            if targets.isEmpty {
                Text("No other agent is running")
            }
            ForEach(targets) { target in
                Button {
                    handOver(item, to: target)
                } label: {
                    Text(target.master ? "Crew master: \(target.label)" : target.label)
                }
            }
        }
        .disabled(targets.isEmpty)
    }

    private func handOver(_ item: TerminalInboxItem, to target: TerminalHandoverTarget) {
        problems[item.id] = nil
        Task { @MainActor in
            do { try await TerminalInboxActions.handOver(item, to: target) }
            catch { problems[item.id] = "Couldn’t hand over: \(error.localizedDescription)" }
        }
    }

    private func makeCard(_ item: TerminalInboxItem) {
        problems[item.id] = nil
        Task { @MainActor in
            if !(await TerminalInboxActions.makeCard(for: item)) {
                problems[item.id] = "GitKittie Tasks is not installed on this device."
            }
        }
    }

    // MARK: Undo

    @ViewBuilder private var undoToast: some View {
        if let notice = model.undoNotice {
            HStack(spacing: 12) {
                Text(notice.title).font(.callout)
                Button("Undo") { model.undo() }
                    .buttonStyle(.borderless).font(.callout.weight(.semibold))
                    .accessibilityIdentifier("terminal-inbox-undo")
                #if os(macOS)
                Text("Z").font(.caption.monospaced()).foregroundStyle(.secondary)
                #endif
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 6, y: 2)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// The API key and model that drafts use. The key is saved in the Keychain, synchronized by iCloud Keychain, and never
/// shown again or sent to a host.
struct TerminalDraftSettingsView: View {
    @AppStorage(TerminalDraftModel.preferenceKey) private var modelID = TerminalDraftModel.standard.rawValue
    @State private var saved = TerminalAnthropicKey.isSaved
    @State private var entry = ""
    @State private var issue: String?
    @State private var note: String?

    var body: some View {
        Section("Drafted Replies") {
            if saved {
                HStack {
                    Label("Key saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("Remove", role: .destructive) {
                        TerminalAnthropicKey.remove()
                        saved = false
                        note = nil
                    }
                }
            } else {
                SecureField("Anthropic API key", text: $entry)
                    .textContentType(.password)
                    .onSubmit(save)
                    .accessibilityIdentifier("terminal-draft-key")
                Button("Save Key", action: save).disabled(entry.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            if let issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            Picker("Model", selection: $modelID) {
                ForEach(TerminalDraftModel.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Text("The key stays in this device’s Keychain and syncs through iCloud Keychain. It is never sent to a host. The host only shares the last turns of the session; this app asks Anthropic for the draft. Without a key, the host drafts with the session’s own subscription.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save() {
        do {
            let stored = try TerminalAnthropicKey.save(entry)
            entry = ""
            saved = true
            issue = nil
            note = stored == .syncing ? nil : "Saved on this device only: it will not sync to your other devices."
        } catch {
            issue = error.localizedDescription
        }
    }
}

struct TerminalDraftSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form { TerminalDraftSettingsView() }
                .formStyle(.grouped)
                .navigationTitle("Draft Settings")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(width: 440, height: 380)
        #endif
    }
}

#if os(iOS)
/// Swipe a Needs you card sideways to put it away: left for Done, right for Later. The cards sit in a scroll view, not
/// a list, so `swipeActions` is not available; this reveals the same two actions behind the card.
private struct SwipeToMark: ViewModifier {
    let enabled: Bool
    let later: () -> Void
    let done: () -> Void
    @State private var offset: CGFloat = 0
    private let threshold: CGFloat = 90

    func body(content: Content) -> some View {
        content
            .offset(x: offset)
            .background(alignment: offset > 0 ? .leading : .trailing) {
                if offset != 0 {
                    Label(offset > 0 ? "Later" : "Done", systemImage: offset > 0 ? "clock" : "checkmark")
                        .font(.callout.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(maxHeight: .infinity)
                        .frame(width: max(abs(offset), 0), alignment: offset > 0 ? .leading : .trailing)
                        .background(offset > 0 ? Color.blue : Color.green, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .clipped()
                }
            }
            .simultaneousGesture(enabled ? DragGesture(minimumDistance: 24)
                .onChanged { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    offset = value.translation.width
                }
                .onEnded { value in
                    let travelled = abs(value.translation.width) > abs(value.translation.height) ? value.translation.width : 0
                    withAnimation(.snappy) { offset = 0 }
                    if travelled <= -threshold { done() } else if travelled >= threshold { later() }
                } : nil)
    }
}

extension View {
    func swipeToMark(enabled: Bool, later: @escaping () -> Void, done: @escaping () -> Void) -> some View {
        modifier(SwipeToMark(enabled: enabled, later: later, done: done))
    }
}
#endif

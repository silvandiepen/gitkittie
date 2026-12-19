import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Chat view

/// Whether this device can type into the session from the chat.
enum ChatAccess: Equatable {
    /// This device has input.
    case input
    /// Someone else has input, but this device may take it.
    case takeable
    /// This device may not type into the session at all.
    case viewOnly
}

/// The agent conversation of a session, shown above the live terminal, with a composer beneath it.
struct TerminalChatView: View {
    let chat: TerminalChat
    let access: ChatAccess
    /// The agent is asking something only the terminal can answer.
    let waitingForTerminal: Bool
    /// The session reports the agent as working (running, or subagents busy).
    let agentWorking: Bool
    /// The session's agent state and subagents, for the live status row.
    let activity: TerminalAgentActivity?
    /// A pending permission request, shown above the composer. Nil when there is none.
    let approval: TerminalApproval?
    let approvalCard: AnyView?
    /// Types the text into the session and submits it. Takes input first when this device must.
    let send: (String) async throws -> Void
    /// Sends Esc to the agent, taking input first when this device must.
    let interrupt: () async throws -> Void
    /// Opens the agent mode and model sheet. Nil when the agent has none.
    let openMode: (() -> Void)?
    /// Opens the image picker. Nil when images cannot be added now.
    let addImage: (() -> Void)?
    let openTerminal: () -> Void

    @AppStorage(TerminalTextSize.preferenceKey) private var fontSize = TerminalTextSize.standard
    @State private var position: String?
    @State private var atBottom: Bool
    @State private var unseen = false
    @State private var scrollTick = 0
    @State private var viewportHeight: CGFloat = 0

    private static let bottomID = "chat-bottom"

    #if os(macOS)
    private let background = TerminalChrome.background
    #else
    private let background = MobileTerminalTheme.background
    #endif

    init(chat: TerminalChat, access: ChatAccess, waitingForTerminal: Bool, agentWorking: Bool,
         activity: TerminalAgentActivity?, approval: TerminalApproval?, approvalCard: AnyView?,
         send: @escaping (String) async throws -> Void, interrupt: @escaping () async throws -> Void,
         openMode: (() -> Void)?, addImage: (() -> Void)?, openTerminal: @escaping () -> Void) {
        self.chat = chat
        self.access = access
        self.waitingForTerminal = waitingForTerminal
        self.agentWorking = agentWorking
        self.activity = activity
        self.approval = approval
        self.approvalCard = approvalCard
        self.send = send
        self.interrupt = interrupt
        self.openMode = openMode
        self.addImage = addImage
        self.openTerminal = openTerminal
        _position = State(initialValue: chat.savedAtBottom ? nil : chat.savedPosition)
        _atBottom = State(initialValue: chat.savedAtBottom)
    }

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if waitingForTerminal { waitingBanner }
            if let approvalCard { approvalCard }
            ChatQuickActions(status: status, access: access, interrupt: interrupt, openMode: openMode, addImage: addImage)
            ChatComposer(chat: chat, access: access, send: send) { scrollTick += 1 }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
        .environment(\.colorScheme, .dark)
        .environment(\.openURL, OpenURLAction { url in
            ["http", "https"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
        })
        .task { await chat.run() }
        .onChange(of: agentWorking, initial: true) { _, working in chat.agentWorking = working }
        .onDisappear {
            chat.savedAtBottom = atBottom
            chat.savedPosition = atBottom ? nil : position
        }
    }

    private var waitingBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard").foregroundStyle(.secondary)
            Text("The agent is waiting for an answer in the terminal")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Open Terminal", action: openTerminal)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(ChatPalette.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 10).padding(.bottom, 4)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var content: some View {
        switch chat.phase {
        case .loading:
            ProgressView("Loading conversation…")
        case .notFound:
            ContentUnavailableView {
                Label(TerminalChat.notFoundText, systemImage: "bubble.left.and.text.bubble.right")
            } actions: {
                Button("Retry") { Task { await chat.load() } }
            }
        case .failed(let message):
            ContentUnavailableView {
                Label("Conversation Unavailable", systemImage: "exclamationmark.circle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { Task { await chat.load() } }
            }
        case .ready:
            if chat.rows.isEmpty && chat.pending.isEmpty && !chat.hasOlder {
                ContentUnavailableView("No Messages Yet", systemImage: "bubble.left")
            } else {
                transcript
            }
        }
    }

    /// What the agent is doing right now, from the host's live reading and the session's state.
    private var status: ChatStatus? {
        let lastDate = chat.rows.last?.message.date
        if chat.live == nil, approval == nil, agentWorking || chat.openCall != nil {
            // An older host sends no live reading: the newest open tool call stands in for it.
            let open = chat.openCall
            return ChatStatus(text: open.map { ChatToolSummary.title(name: $0.message.name, input: $0.message.text) + "…" } ?? "Thinking…",
                              since: open?.message.date ?? lastDate, spinning: true,
                              systemImage: open == nil ? "ellipsis.bubble" : "wrench.and.screwdriver")
        }
        return ChatStatus.make(live: chat.live, state: activity?.state, subagents: activity?.roster ?? [],
                               approval: approval?.headline, waitingForTerminal: waitingForTerminal, lastActivity: lastDate)
    }

    private var transcript: some View {
        let running: Set<String> = Set(chat.live?.calls.map(\.call) ?? (chat.openCall?.message.call.map { [$0] } ?? []))
        let status = status
        let items = ChatTimeline.build(rows: chat.rows, pending: chat.pending, activity: status)
        let size = CGFloat(fontSize)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if chat.hasOlder { olderSentinel(firstID: items.first?.id) }
                    // Scrolling up asks for the page before while a few rows are still above the
                    // reader, so the top is usually loaded before it is reached (GITKITTIE-202).
                    let nearTop = chat.hasOlder ? Set(items.prefix(Self.prefetchRows).map(\.id)) : []
                    ForEach(items) { item in
                        ChatItemView(item: item, size: size, running: running)
                            .padding(.top, item.gap)
                            .id(item.id)
                            .onAppear { if nearTop.contains(item.id) { requestOlder(firstID: items.first?.id) } }
                    }
                    Color.clear.frame(height: 1)
                        .id(Self.bottomID)
                        .onAppear { bottomChanged(visible: true) }
                        .onDisappear { bottomChanged(visible: false) }
                        .accessibilityHidden(true)
                }
                .scrollTargetLayout()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .defaultScrollAnchor(.bottom)
            .scrollPosition(id: $position, anchor: .top)
            .background {
                GeometryReader { geometry in
                    Color.clear.onChange(of: geometry.size.height, initial: true) { _, height in
                        viewportHeight = height
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    let count = chat.unseenCount
                    Button {
                        Task {
                            if chat.hasNewer { await chat.loadNewer() }
                            unseen = false
                            withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down")
                            if count > 0 { Text(count == 1 ? "1 new" : "\(count) new").monospacedDigit() }
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, count > 0 ? 12 : 0)
                        .frame(minWidth: 36, minHeight: 36)
                        .background(count > 0 ? AnyShapeStyle(ChatPalette.userBubble) : AnyShapeStyle(.regularMaterial), in: Capsule())
                        .foregroundStyle(.white)
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 12).padding(.bottom, 10)
                    .accessibilityLabel(count > 0 ? "Scroll to bottom, \(count) new" : "Scroll to bottom")
                    .accessibilityHint("Scrolls to the newest message")
                    .accessibilityIdentifier("terminal-chat-scroll-bottom")
                    .transition(.opacity)
                }
            }
            .onChange(of: chat.arrivals) {
                if atBottom {
                    proxy.scrollTo(Self.bottomID, anchor: .bottom)
                } else {
                    unseen = true
                }
            }
            // The keyboard opening or closing changes the height; the newest message stays in view.
            .onChange(of: viewportHeight) {
                if atBottom { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            }
            .onChange(of: chat.pending.count) {
                if chat.pending.count > 0 { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            }
            // A live line appearing below the newest message follows the reader only at the bottom.
            .onChange(of: status != nil) {
                if atBottom { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            }
            .onChange(of: scrollTick) {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        }
    }

    /// How many rows from the top of what is loaded start loading the page before.
    private static let prefetchRows = 8

    /// Sits above the oldest loaded message; coming into view asks for the page before it.
    @ViewBuilder private func olderSentinel(firstID: String?) -> some View {
        VStack(spacing: 6) {
            if chat.loadingOlder {
                ProgressView().controlSize(.small)
            } else if let problem = chat.olderProblem {
                Text(problem).font(.caption).foregroundStyle(.orange)
                Button("Retry") { requestOlder(firstID: firstID) }.controlSize(.small)
            } else {
                Button("Load earlier messages") { requestOlder(firstID: firstID) }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear { requestOlder(firstID: firstID) }
    }

    private func requestOlder(firstID: String?) {
        guard !chat.loadingOlder else { return }
        // The row at the top of the viewport stays where it is when older rows are inserted above.
        let anchor = position ?? firstID
        Task {
            guard await chat.loadOlder(), let anchor else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { position = anchor }
        }
    }

    private func bottomChanged(visible: Bool) {
        let reached = visible && !chat.hasNewer
        atBottom = reached
        if reached { unseen = false }
        chat.setAtBottom(reached)
        // The reader ran into the end of what is held in memory: bring the newer pages back.
        if visible && chat.hasNewer { Task { await chat.loadNewer() } }
    }
}

// MARK: - Composer

/// The iMessage-style field under the conversation: a rounded multi-line field and a round send button.
private struct ChatComposer: View {
    let chat: TerminalChat
    let access: ChatAccess
    let send: (String) async throws -> Void
    let sent: () -> Void

    @State private var text = ""
    @State private var sending = false
    @State private var issue: String?
    @StateObject private var dictation = TerminalDictation()
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { access != .viewOnly && !trimmed.isEmpty && !sending }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 8) {
                field
                if access != .viewOnly { DictationButton(dictation: dictation, text: $text) }
                sendButton
            }
            if let problem = dictation.issue {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .accessibilityLabel("Dictation problem. \(problem)")
            }
            if let issue {
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .accessibilityLabel("Couldn’t send. \(issue)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .onAppear {
            if access != .viewOnly { focused = true }
        }
        .onDisappear { dictation.cancel() }
    }

    @ViewBuilder private var field: some View {
        let base = TextField(access == .viewOnly ? "View only" : "Message", text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(1...6)
            .focused($focused)
            .disabled(access == .viewOnly)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .background(ChatPalette.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .accessibilityLabel("Message")
            .accessibilityIdentifier("terminal-chat-field")
        #if os(macOS)
        // Return sends, Shift-Return starts a new line.
        base.onKeyPress(keys: [.return], phases: .down) { press in
            if press.modifiers.contains(.shift) {
                text += "\n"
            } else {
                submit()
            }
            return .handled
        }
        #else
        base
        #endif
    }

    private var sendButton: some View {
        Button(action: submit) {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(canSend ? Color.white : Color.white.opacity(0.35))
                .frame(width: 30, height: 30)
                .background(canSend ? ChatPalette.userBubble : Color.white.opacity(0.12), in: Circle())
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityLabel("Send")
        .accessibilityIdentifier("terminal-chat-send")
    }

    private func submit() {
        let message = trimmed
        guard canSend else { return }
        dictation.cancel()
        sending = true
        issue = nil
        Task {
            do {
                try await send(message)
                chat.noteSent(message)
                text = ""
                sent()
            } catch {
                issue = error.localizedDescription
            }
            sending = false
            focused = true
        }
    }
}

// MARK: - Timeline

/// One entry of the transcript: a message bubble, a run of agent steps, or a quiet caption.
struct ChatItem: Identifiable {
    enum Kind {
        case time(Date)
        case notice(ChatMessage)
        case message(ChatMessage)
        case pending(ChatPending)
        case steps([ChatRow])
        /// What the agent is doing now, with the time since it began (when known).
        case activity(ChatStatus)
    }

    let id: String
    let kind: Kind
    /// `user` or `assistant` for things that sit on a side; nil for centred captions.
    let side: String?
    var gap: CGFloat = 0
}

enum ChatTimeline {
    static let timeGap: TimeInterval = 15 * 60

    static func build(rows: [ChatRow], pending: [ChatPending], activity: ChatStatus? = nil) -> [ChatItem] {
        var items: [ChatItem] = []
        var steps: [ChatRow] = []
        var lastDate: Date?

        func flush() {
            guard let first = steps.first else { return }
            items.append(ChatItem(id: "steps-" + first.id, kind: .steps(steps), side: "assistant"))
            steps = []
        }
        func noteTime(_ date: Date?, id: String) {
            guard let date else { return }
            if let lastDate, date.timeIntervalSince(lastDate) > timeGap {
                flush()
                items.append(ChatItem(id: "time-" + id, kind: .time(date), side: nil))
            }
            lastDate = date
        }

        for row in rows {
            let message = row.message
            noteTime(message.date, id: message.id)
            switch message.kind {
            case "thinking", "tool_call", "tool_result":
                steps.append(row)
            case "notice":
                flush()
                items.append(ChatItem(id: message.id, kind: .notice(message), side: nil))
            default:
                flush()
                items.append(ChatItem(id: message.id, kind: .message(message),
                                      side: message.role == "user" ? "user" : "assistant"))
            }
        }
        flush()
        for item in pending {
            noteTime(item.sentAt, id: item.id.uuidString)
            items.append(ChatItem(id: "pending-" + item.id.uuidString, kind: .pending(item), side: "user"))
        }

        if let activity {
            items.append(ChatItem(id: "activity", kind: .activity(activity), side: "assistant"))
        }

        for index in items.indices where index > 0 {
            let previous = items[index - 1]
            let current = items[index]
            if case .steps = current.kind {
                items[index].gap = 8
            } else if case .steps = previous.kind {
                items[index].gap = 8
            } else if case .activity = current.kind {
                items[index].gap = 8
            } else if let side = current.side, side == previous.side {
                items[index].gap = 3
            } else {
                items[index].gap = 14
            }
        }
        return items
    }
}

// MARK: - Rows

enum ChatPalette {
    #if os(macOS)
    static let accent = TerminalChrome.accent
    #else
    static let accent = MobileTerminalTheme.accent
    #endif
    /// The accent deepened until light text reads on it; the fill of the reader's own bubbles.
    static let userBubble = Color(red: 0.11, green: 0.50, blue: 0.64)
    /// The raised neutral fill of assistant bubbles and the composer field.
    static let raised = Color.white.opacity(0.10)
}

private struct ChatItemView: View {
    let item: ChatItem
    let size: CGFloat
    var running: Set<String> = []

    var body: some View {
        switch item.kind {
        case .time(let date):
            Text(Self.caption(for: date))
                .font(.system(size: size - 3, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Self.caption(for: date))
        case .notice(let message):
            Text(message.text)
                .font(.system(size: size - 2))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .contextMenu { ChatCopyButton(title: "Copy", text: message.text) }
        case .message(let message):
            if message.role == "user" {
                ChatUserBubble(message: message, size: size, dimmed: false)
            } else {
                ChatAssistantBubble(message: message, size: size)
            }
        case .pending(let pending):
            ChatUserBubble(message: ChatMessage(id: pending.id.uuidString, role: "user", kind: "text",
                                                text: pending.text, name: nil, call: nil, time: nil, truncated: nil, error: nil),
                           size: size, dimmed: true)
        case .steps(let rows):
            ChatSteps(rows: rows, size: size, running: running)
        case .activity(let status):
            ChatActivity(status: status, size: size)
        }
    }

    static func caption(for date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(.dateTime.hour().minute())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

/// Hugs its content, sits on one side, and never grows past about 82% of the width or 640 pt.
private struct ChatBubbleLayout: Layout {
    let trailing: Bool
    static let fraction: CGFloat = 0.82
    static let cap: CGFloat = 640

    private func width(for proposal: ProposedViewSize) -> CGFloat {
        guard let width = proposal.width, width.isFinite else { return Self.cap }
        return width
    }

    private func childProposal(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(Self.cap, width(for: proposal) * Self.fraction), height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(childProposal(proposal))
        return CGSize(width: width(for: proposal), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(childProposal(ProposedViewSize(width: bounds.width, height: nil)))
        let x = trailing ? bounds.maxX - size.width : bounds.minX
        child.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(width: size.width, height: size.height))
    }
}

private struct ChatUserBubble: View {
    let message: ChatMessage
    let size: CGFloat
    let dimmed: Bool

    var body: some View {
        ChatBubbleLayout(trailing: true) {
            VStack(alignment: .trailing, spacing: 4) {
                ChatInlineText(text: ChatInline.plain(message.text), size: size)
                if message.isTruncated { ChatTruncatedHint() }
            }
            .padding(.horizontal, 13).padding(.vertical, 8)
            .background(ChatPalette.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .opacity(dimmed ? 0.6 : 1)
            .contextMenu { ChatCopyButton(title: "Copy Message", text: message.text) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(dimmed ? "You, sending" : "You")
    }
}

private struct ChatAssistantBubble: View {
    let message: ChatMessage
    let size: CGFloat

    var body: some View {
        ChatBubbleLayout(trailing: false) {
            VStack(alignment: .leading, spacing: 4) {
                ChatMarkdownView(text: message.text, size: size)
                if message.isTruncated { ChatTruncatedHint() }
            }
            .padding(.horizontal, 13).padding(.vertical, 8)
            .background(ChatPalette.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contextMenu { ChatCopyButton(title: "Copy Message", text: message.text) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Assistant")
    }
}

/// Consecutive thinking and tool rows between two messages, as one quiet row. One step shows itself.
private struct ChatSteps: View {
    let rows: [ChatRow]
    let size: CGFloat
    let running: Set<String>
    @State private var expanded = false

    private func isRunning(_ row: ChatRow) -> Bool {
        row.result == nil && row.message.kind == "tool_call" && row.message.call.map(running.contains) == true
    }

    var body: some View {
        if rows.count == 1, let row = rows.first {
            ChatStepView(row: row, size: size, running: isRunning(row))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                    HStack(spacing: 6) {
                        if rows.last.map(isRunning) == true {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: rows.contains { $0.result?.isError == true } ? "exclamationmark.triangle" : "wrench.and.screwdriver")
                        }
                        Text("\(rows.last.map(ChatStepView.title) ?? "Steps") · \(rows.count) steps")
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.right")
                            .font(.system(size: size - 5, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .font(.system(size: size - 1))
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(rows.last.map(ChatStepView.title) ?? "Steps"), \(rows.count) steps")
                .accessibilityHint(expanded ? "Hides the steps" : "Shows the steps")
                if expanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(rows) { ChatStepView(row: $0, size: size, running: isRunning($0)) }
                    }
                    .padding(.leading, 10)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The agent's live action: a spinner, what it is doing and for how long. It is not part of the conversation file,
/// so it goes when the step does.
private struct ChatActivity: View {
    let status: ChatStatus
    let size: CGFloat

    var body: some View {
        ChatBubbleLayout(trailing: false) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 8) {
                    if status.spinning {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    } else {
                        Image(systemName: status.systemImage).foregroundStyle(.orange).accessibilityHidden(true)
                    }
                    Text(label(at: context.date))
                        .font(.system(size: size - 1))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 13).padding(.vertical, 9)
            .background(ChatPalette.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("terminal-chat-status")
    }

    private func label(at now: Date) -> String {
        guard let since = status.since else { return status.text }
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        guard seconds >= 2 else { return status.text }
        let elapsed = seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
        return "\(status.text) · \(elapsed)"
    }
}

/// Interrupt, mode and image: the few terminal actions a chat reader reaches for, above the composer.
private struct ChatQuickActions: View {
    let status: ChatStatus?
    let access: ChatAccess
    let interrupt: () async throws -> Void
    let openMode: (() -> Void)?
    let addImage: (() -> Void)?
    @State private var issue: String?
    @State private var interrupting = false

    private var canAct: Bool { access != .viewOnly }

    var body: some View {
        let showsInterrupt = canAct && status?.spinning == true
        if showsInterrupt || (canAct && (openMode != nil || addImage != nil)) {
            VStack(alignment: .leading, spacing: 2) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if showsInterrupt {
                            chip("Interrupt", systemImage: "stop.circle", tint: .red, busy: interrupting) {
                                guard !interrupting else { return }
                                interrupting = true
                                issue = nil
                                Task {
                                    do { try await interrupt() } catch { issue = error.localizedDescription }
                                    interrupting = false
                                }
                            }
                            .accessibilityIdentifier("terminal-chat-interrupt")
                            .accessibilityHint("Sends Escape to the agent")
                        }
                        if let openMode {
                            chip("Mode", systemImage: "slider.horizontal.3", tint: nil, busy: false, action: openMode)
                                .accessibilityIdentifier("terminal-chat-mode")
                        }
                        if let addImage {
                            chip("Image", systemImage: "photo", tint: nil, busy: false, action: addImage)
                                .accessibilityIdentifier("terminal-chat-image")
                        }
                    }
                    .padding(.horizontal, 10)
                }
                if let issue {
                    Text(issue).font(.caption).foregroundStyle(.orange).padding(.horizontal, 12)
                }
            }
            .padding(.top, 4)
        }
    }

    private func chip(_ title: String, systemImage: String, tint: Color?, busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if busy { ProgressView().controlSize(.mini) } else { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(tint ?? Color.primary)
            .padding(.horizontal, 12).frame(minHeight: 32)
            .background(ChatPalette.raised, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct ChatStepView: View {
    let row: ChatRow
    let size: CGFloat
    var running = false

    static func title(_ row: ChatRow) -> String {
        switch row.message.kind {
        case "thinking": "Thinking"
        case "tool_call": ChatToolSummary.title(name: row.message.name, input: row.message.text)
        default: "Tool result"
        }
    }

    var body: some View {
        let message = row.message
        switch message.kind {
        case "thinking":
            ChatDisclosure(label: "Thinking", summary: nil, systemImage: "ellipsis.bubble",
                           accessibility: "Thinking", message: message, size: size, result: nil)
        case "tool_call":
            ChatDisclosure(label: ChatToolSummary.title(name: message.name, input: message.text),
                           summary: row.result.map(ChatToolSummary.resultSummary),
                           systemImage: running ? "circle.dotted" : (row.result?.isError == true ? "xmark.circle" : "checkmark.circle"),
                           running: running, failed: row.result?.isError == true,
                           accessibility: "Tool call, \(message.name ?? "tool")",
                           message: message, size: size, result: row.result)
        default:
            ChatDisclosure(label: "Tool result", summary: ChatToolSummary.firstLine(of: message.text),
                           systemImage: "text.alignleft", accessibility: "Tool result",
                           message: message, size: size, result: nil)
        }
    }
}

private struct ChatTruncatedHint: View {
    var body: some View {
        Text("Shortened. The full text is in the conversation file on the host.")
            .font(.caption2)
            .foregroundStyle(.secondary)
    }
}

/// Thinking, a tool call (with the result that answered it) or an unpaired result, collapsed.
private struct ChatDisclosure: View {
    let label: String
    let summary: String?
    let systemImage: String
    var running = false
    var failed = false
    let accessibility: String
    let message: ChatMessage
    let size: CGFloat
    let result: ChatMessage?
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                detail(message.text, truncated: message.isTruncated, monospaced: message.kind != "thinking")
                if let result {
                    Text("Result").font(.system(size: size - 2, weight: .semibold)).foregroundStyle(.secondary)
                    detail(result.text, truncated: result.isTruncated, monospaced: true)
                }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                if running {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: systemImage).foregroundStyle(failed ? Color.red : Color.secondary)
                }
                Text(label).fontWeight(.semibold)
                if let summary, !summary.isEmpty {
                    Text(summary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.system(size: size - 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([accessibility, summary].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(expanded ? "Collapses the details" : "Shows the details")
        }
        .font(.system(size: size - 1))
        .tint(.secondary)
        .contextMenu {
            ChatCopyButton(title: message.kind == "tool_call" ? "Copy Input" : "Copy", text: message.text)
            if let result { ChatCopyButton(title: "Copy Result", text: result.text) }
        }
    }

    private func detail(_ text: String, truncated: Bool, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: text)
                    .font(.system(size: size - 1, design: monospaced ? .monospaced : .default))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: !monospaced ? false : true, vertical: true)
            }
            if truncated { ChatTruncatedHint() }
        }
    }
}

private struct ChatCopyButton: View {
    let title: String
    let text: String

    var body: some View {
        Button(title, systemImage: "doc.on.doc") { ChatClipboard.copy(text) }
    }
}

enum ChatClipboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

/// One line that says what a tool call does, from its compact JSON input.
enum ChatToolSummary {
    private static let keys = ["command", "file_path", "path", "pattern", "query", "url", "description", "prompt", "cmd"]

    static func line(for input: String) -> String {
        if let data = input.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in keys {
                if let value = object[key] as? String, !value.isEmpty { return firstLine(of: value) }
            }
            for key in object.keys.sorted() {
                if let value = object[key] as? String, !value.isEmpty { return firstLine(of: value) }
            }
        }
        return firstLine(of: input)
    }

    /// A short human line for a tool call, from its (possibly truncated) JSON input.
    static func title(name: String?, input: String) -> String {
        let tool = name ?? "Tool"
        let object = (input.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
        func string(_ key: String) -> String? {
            if let value = object?[key] as? String, !value.trimmingCharacters(in: .whitespaces).isEmpty { return value }
            return object == nil ? loose(key, in: input) : nil
        }
        func clipped(_ text: String, _ limit: Int) -> String {
            let line = firstLine(of: text)
            return line.count > limit ? String(line.prefix(limit)) + "…" : line
        }
        func fileName(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }

        let lower = tool.lowercased()
        if tool.hasPrefix("mcp__") {
            let parts = tool.components(separatedBy: "__").filter { !$0.isEmpty }
            if parts.count >= 3 {
                return "\(parts[1].replacingOccurrences(of: "_", with: " ")): \(parts[2...].joined(separator: " ").replacingOccurrences(of: "_", with: " "))"
            }
        }
        switch lower {
        case "bash":
            if let text = string("description") { return clipped(text, 100) }
            if let text = string("command") { return clipped(text, 100) }
        case "read", "edit", "multiedit", "write", "notebookedit":
            if let path = string("file_path") ?? string("notebook_path") ?? string("path") {
                let verb = lower == "read" ? "Read" : (lower == "write" ? "Write" : "Edit")
                return "\(verb) \(fileName(path))"
            }
        case "grep", "glob":
            if let pattern = string("pattern") ?? string("query") { return "Search for \(clipped(pattern, 60))" }
        case "agent", "task":
            if let text = string("description") ?? string("prompt") { return "Agent: \(clipped(text, 80))" }
        default:
            break
        }
        // Codex shell-style calls: a command string or array, or `cmd`.
        if let list = object?["command"] as? [Any] {
            let words = list.compactMap { $0 as? String }
            if let last = words.last, !last.isEmpty {
                return clipped(words.count >= 3 && words[1].hasPrefix("-") ? last : words.joined(separator: " "), 100)
            }
        }
        if ["shell", "exec_command", "local_shell", "shell_command", "container.exec", "exec"].contains(lower) {
            if let text = string("command") ?? string("cmd") { return clipped(text, 100) }
        }
        return tool
    }

    /// What the agent is doing while these calls are open: "Running `npm test`", "Editing Foo.swift",
    /// "Reading 3 files". Nil when there are none.
    static func liveTitle(_ calls: [ChatLiveCall]) -> String? {
        guard let first = calls.first else { return nil }
        if calls.count > 1 {
            let names = Set(calls.map { $0.name.lowercased() })
            if names == ["read"] { return "Reading \(calls.count) files…" }
            if names.isSubset(of: ["edit", "multiedit", "write", "notebookedit"]) { return "Editing \(calls.count) files…" }
            if names.isSubset(of: ["grep", "glob"]) { return "Searching the project…" }
            if names == [first.name.lowercased()] { return "\(single(first)) · +\(calls.count - 1) more" }
            return "\(single(first)) · +\(calls.count - 1) more tools"
        }
        return single(first)
    }

    private static func single(_ call: ChatLiveCall) -> String {
        let object = (call.input.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
        func string(_ key: String) -> String? {
            if let value = object?[key] as? String, !value.trimmingCharacters(in: .whitespaces).isEmpty { return value }
            return object == nil ? loose(key, in: call.input) : nil
        }
        func clipped(_ text: String, _ limit: Int) -> String {
            let line = firstLine(of: text)
            return line.count > limit ? String(line.prefix(limit)) + "…" : line
        }
        func fileName(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
        let name = call.name
        let lower = name.lowercased()
        if name.hasPrefix("mcp__") {
            return title(name: name, input: call.input).capitalizedFirst + "…"
        }
        switch lower {
        case "bash":
            if let text = string("command") { return "Running `\(clipped(text, 70))`…" }
        case "read":
            if let path = string("file_path") ?? string("path") { return "Reading \(fileName(path))…" }
        case "edit", "multiedit", "notebookedit":
            if let path = string("file_path") ?? string("notebook_path") ?? string("path") { return "Editing \(fileName(path))…" }
        case "write":
            if let path = string("file_path") ?? string("path") { return "Writing \(fileName(path))…" }
        case "grep", "glob":
            if let pattern = string("pattern") ?? string("query") { return "Searching for \(clipped(pattern, 50))…" }
        case "agent", "task":
            if let text = string("description") ?? string("prompt") { return "Subagent: \(clipped(text, 70))…" }
            return "Running a subagent…"
        case "webfetch":
            if let url = string("url") { return "Fetching \(URL(string: url)?.host ?? clipped(url, 50))…" }
        case "websearch":
            if let query = string("query") { return "Searching the web for \(clipped(query, 50))…" }
        case "todowrite":
            return "Updating the task list…"
        default:
            break
        }
        let described = title(name: name, input: call.input)
        // A shell-style call (Codex) already reads as its command; anything else is named by its tool.
        return described == name ? "Running \(name)…" : "Running `\(clipped(described, 70))`…"
    }

    /// One short line about a tool's result: how it failed, how long it was, or its first line.
    static func resultSummary(_ result: ChatMessage) -> String {
        let line = firstLine(of: result.text)
        let lines = result.text.split(whereSeparator: \.isNewline).count
        if result.isError { return line.isEmpty ? "Failed" : "Failed · " + line }
        if lines > 3 { return "\(lines) lines" }
        return line
    }

    /// Pulls a string value out of JSON that was cut short and no longer parses.
    private static func loose(_ key: String, in input: String) -> String? {
        guard let range = input.range(of: "\"\(key)\"") else { return nil }
        var rest = input[range.upperBound...].drop { $0 == " " || $0 == ":" }
        guard rest.first == "\"" else { return nil }
        rest = rest.dropFirst()
        var result = ""
        var escaped = false
        for character in rest {
            if escaped {
                result.append(character == "n" ? "\n" : character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                break
            } else {
                result.append(character)
            }
        }
        return result.isEmpty ? nil : result
    }

    static func firstLine(of text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 120 ? String(trimmed.prefix(120)) + "…" : trimmed
    }
}

// MARK: - Markdown rendering

private final class ChatBlocksBox {
    let blocks: [ChatMarkdownBlock]
    init(_ blocks: [ChatMarkdownBlock]) { self.blocks = blocks }
}

private enum ChatBlocksCache {
    static let cache: NSCache<NSString, ChatBlocksBox> = {
        let cache = NSCache<NSString, ChatBlocksBox>()
        cache.countLimit = 400
        return cache
    }()

    static func blocks(for text: String) -> [ChatMarkdownBlock] {
        let key = text as NSString
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let blocks = ChatMarkdown.blocks(from: text)
        cache.setObject(ChatBlocksBox(blocks), forKey: key)
        return blocks
    }
}

/// Renders an agent's Markdown answer. Depends only on `ChatMarkdown.blocks(from:)`.
private struct ChatMarkdownView: View {
    let text: String
    let size: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(ChatBlocksCache.blocks(for: text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let content):
                    ChatInlineText(text: ChatInline.attributed(content), size: size * headingScale(level), weight: .semibold)
                        .padding(.top, 2)
                        .accessibilityAddTraits(.isHeader)
                case .paragraph(let content):
                    ChatInlineText(text: ChatInline.attributed(content), size: size)
                case .bullet(let items):
                    list(items.map { (marker: "•", body: $0) })
                case .numbered(let items):
                    list(items.enumerated().map { (marker: "\($0.offset + 1).", body: $0.element) })
                case .code(let language, let content):
                    ChatCodeBlock(language: language, text: content, size: size)
                case .table(let headers, let rows):
                    ChatTable(headers: headers, rows: rows, size: size)
                case .rule:
                    Divider().opacity(0.5)
                }
            }
        }
    }

    private func headingScale(_ level: Int) -> CGFloat {
        switch level {
        case 1: 1.45
        case 2: 1.25
        case 3: 1.12
        default: 1.0
        }
    }

    private func list(_ items: [(marker: String, body: String)]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.marker).monospacedDigit().foregroundStyle(.secondary)
                        .font(.system(size: size))
                        .accessibilityHidden(true)
                    ChatInlineText(text: ChatInline.attributed(item.body), size: size)
                }
            }
        }
    }
}

private struct ChatCodeBlock: View {
    let language: String?
    let text: String
    let size: CGFloat
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(language ?? "").font(.system(size: size - 3)).foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    ChatClipboard.copy(text)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: size - 3))
                .foregroundStyle(.secondary)
                .accessibilityLabel("Copy code")
            }
            // Code must not reflow: a wrapped command is a different command.
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: text)
                    .font(.system(size: size - 1, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(language.map { "Code, \($0)" } ?? "Code")
    }
}

/// A table wide enough to matter scrolls rather than squeezing its columns.
private struct ChatTable: View {
    let headers: [String]
    let rows: [[String]]
    let size: CGFloat

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                row(headers, isHeader: true)
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { index, cells in
                    row(cells, isHeader: false)
                    if index < rows.count - 1 { Divider().opacity(0.35) }
                }
            }
            .padding(8)
            .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .accessibilityLabel("Table, \(rows.count) rows")
    }

    private func row(_ cells: [String], isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                Text(ChatInline.attributed(cell))
                    .font(.system(size: size - 2, weight: isHeader ? .semibold : .regular))
                    .frame(minWidth: 60, maxWidth: 260, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Inline text

private final class ChatInlineBox {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

enum ChatInline {
    /// Emphasis, code spans and links come from `AttributedString`; anything it cannot parse
    /// falls back to the literal text rather than vanishing.
    static func attributed(_ content: String) -> AttributedString {
        // Parsed once per text: a redraw (every poll that brings news) does not parse each line again (GITKITTIE-202).
        let key = content as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        let parsed = (try? AttributedString(markdown: content, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(content)
        cache.setObject(ChatInlineBox(parsed), forKey: key)
        return parsed
    }

    private static let cache: NSCache<NSString, ChatInlineBox> = {
        let cache = NSCache<NSString, ChatInlineBox>()
        cache.countLimit = 2000
        return cache
    }()

    static func plain(_ content: String) -> AttributedString { AttributedString(content) }
}

/// A run of prose. Selectable with real ranges: SwiftUI's `textSelection` on the Mac, a
/// non-editable `UITextView` on iOS (where `textSelection` selects a whole block at a time).
private struct ChatInlineText: View {
    let text: AttributedString
    let size: CGFloat
    var weight: Font.Weight = .regular

    var body: some View {
        #if os(macOS)
        Text(text)
            .font(.system(size: size, weight: weight))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        #else
        ChatSelectableText(text: text, size: size, weight: weight)
        #endif
    }
}

#if os(iOS)
private struct ChatSelectableText: UIViewRepresentable {
    let text: AttributedString
    let size: CGFloat
    let weight: Font.Weight

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.overrideUserInterfaceStyle = .dark
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.linkTextAttributes = [.foregroundColor: UIColor(ChatPalette.accent)]
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let attributed = rendered()
        if !view.attributedText.isEqual(to: attributed) { view.attributedText = attributed }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context: Context) -> CGSize? {
        // Hug the text: the widest line that fits, not the whole proposal.
        let available = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 10_000
        let bounds = rendered().boundingRect(with: CGSize(width: available, height: .greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let width = min(available, ceil(bounds.width) + 1)
        let fitted = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fitted.height))
    }

    /// Maps the Markdown inline intents onto fonts, since `NSAttributedString` has no use for them.
    private func rendered() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let color = UIColor(white: 0.93, alpha: 1)
        let base = UIFont.systemFont(ofSize: size, weight: uiWeight)
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = base
            if intent.contains(.code) {
                font = .monospacedSystemFont(ofSize: size - 1, weight: .regular)
            } else {
                var traits: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if !traits.isEmpty, let descriptor = base.fontDescriptor.withSymbolicTraits(traits) {
                    font = UIFont(descriptor: descriptor, size: size)
                }
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if let link = run.link { attributes[.link] = link }
            if run.strikethroughStyle != nil { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            result.append(NSAttributedString(string: String(text[run.range].characters), attributes: attributes))
        }
        return result
    }

    private var uiWeight: UIFont.Weight { weight == .semibold ? .semibold : .regular }

    final class Coordinator: NSObject, UITextViewDelegate {
        func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange,
                      interaction: UITextItemInteraction) -> Bool {
            ["http", "https"].contains(URL.scheme?.lowercased() ?? "")
        }
    }
}
#endif

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

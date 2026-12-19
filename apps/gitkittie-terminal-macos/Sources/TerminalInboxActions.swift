import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What the inbox does to a session or to Tasks: send it text, answer its questions, make a card, hand an item over.

/// A live agent session an item can be handed to.
struct TerminalHandoverTarget: Identifiable, Equatable {
    let host: TerminalHost
    let session: TerminalSession
    /// The master of a crew: offered first.
    let master: Bool
    var id: String { "\(host.id.uuidString)|\(session.folderKey)" }
    var label: String {
        let agent = session.agentActivity?.name?.label ?? "Agent"
        return "\(session.name) · \(host.name) · \(agent)"
    }
}

enum TerminalInboxActions {
    /// Other live agent sessions on any host, a crew's master first, then by name.
    static func handoverTargets(for item: TerminalInboxItem, among sources: [TerminalInboxSource]) -> [TerminalHandoverTarget] {
        var targets: [TerminalHandoverTarget] = []
        for source in sources {
            for session in source.sessions where CrewRole.tools.contains(session.agent_name ?? "")
                && !session.isLogin && !session.isNativeITerm && session.job_id == nil && source.canAttach(session) {
                if source.host.id == item.host.id, session.stableIdentity == item.session?.stableIdentity { continue }
                targets.append(TerminalHandoverTarget(host: source.host, session: session, master: session.crew?.role == "master"))
            }
        }
        return targets.sorted { a, b in
            a.master != b.master ? a.master : a.label.localizedStandardCompare(b.label) == .orderedAscending
        }
    }

    // MARK: Text into a session

    /// Runs `body` while this device holds input on the session: attaches, takes input, runs, lets go.
    @MainActor static func withInput<T>(_ session: TerminalSession, on host: TerminalHost,
                                        _ body: (TerminalConnection) async throws -> T) async throws -> T {
        let connection = TerminalConnection()
        let attachment = Task { await connection.run(host: host, target: session) }
        defer { attachment.cancel() }
        try await TerminalApprovalResponder.wait("connect to the session") { connection.connected || connection.problem != nil }
        if let problem = connection.problem { throw TerminalHostError.detail(problem) }
        guard connection.mayControl else { throw TerminalHostError.detail("This device may not answer for this session.") }
        if !connection.youControl {
            connection.takeControl()
            try await TerminalApprovalResponder.wait("take input") { connection.youControl }
        }
        let result = try await body(connection)
        connection.releaseControl()
        return result
    }

    /// Types `text` into the session and submits it.
    @MainActor static func send(_ text: String, to session: TerminalSession, on host: TerminalHost) async throws {
        // Claude Code and Codex both accept a bracketed paste, which keeps line breaks as line breaks.
        let agent = CrewRole.tools.contains(session.agent_name ?? "")
        let payload = try TerminalDraftPayload.make(agent ? text : text.replacingOccurrences(of: "\n", with: " "),
                                                    submit: true, bracketed: agent)
        try await withInput(session, on: host) { connection in
            guard await connection.sendDraft(payload) else { throw TerminalDraftError.delivery }
        }
    }

    /// Answers an approval the way the session's card would, without opening the session.
    @MainActor static func answerApproval(_ session: TerminalSession, on host: TerminalHost, approval: TerminalApproval,
                                          choice: TerminalApproval.Choice, note: String?) async throws -> TerminalSession {
        try await withInput(session, on: host) { _ in
            try await TerminalHTTP.answerApproval(session, on: host, approvalID: approval.id, choice: choice.id, note: note).session
        }
    }

    /// Answers a question panel the way the session's card would, without opening the session.
    @MainActor static func answerQuestions(_ session: TerminalSession, on host: TerminalHost, questions: TerminalQuestions,
                                           action: TerminalQuestionsCard.Action) async throws -> TerminalSession {
        try await withInput(session, on: host) { _ in
            switch action {
            case .open: try await TerminalHTTP.answerQuestions(session, on: host, pendingID: questions.id, action: "open").session
            case .close: try await TerminalHTTP.answerQuestions(session, on: host, pendingID: questions.id, action: "close").session
            case .skip: try await TerminalHTTP.answerQuestions(session, on: host, pendingID: questions.id, action: "skip").session
            case .option(let number):
                try await TerminalHTTP.answerQuestions(session, on: host, pendingID: questions.id, action: "answer", choice: number).session
            case .text(let text):
                try await TerminalHTTP.answerQuestions(session, on: host, pendingID: questions.id, action: "answer", text: text).session
            }
        }
    }

    // MARK: Hand over

    /// The text a hand-over sends: why the item waits, where, and the agent's last message.
    static func handoverMessage(for item: TerminalInboxItem, lastMessage: String?) -> String {
        var lines = ["Handed over from the Needs you inbox.",
                     "Waiting: \(item.reason).",
                     "Session: \(item.sessionName) on \(item.host.name)" + (item.agent.map { " (\($0.label))" } ?? "") + "."]
        if let lastMessage = lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !lastMessage.isEmpty {
            lines.append("Its last message:")
            lines.append(String(lastMessage.prefix(3000)))
        }
        lines.append("Please look into it and tell me what you find or decide.")
        return lines.joined(separator: "\n")
    }

    /// The agent's last message in the session, nil when the host has no transcript for it.
    static func lastAgentMessage(of session: TerminalSession, on host: TerminalHost) async -> String? {
        guard var parts = URLComponents(url: host.endpoint("session-conversation"), resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = [URLQueryItem(name: "socket", value: session.socket), URLQueryItem(name: "id", value: session.id),
                            URLQueryItem(name: "generation", value: session.generation), URLQueryItem(name: "limit", value: "12")]
        guard let url = parts.url, let request = try? TerminalHTTP.request(url, hostID: host.id),
              let page: ChatPage = try? await TerminalHTTP.fetch(request, on: host) else { return nil }
        return page.messages.last { $0.role == "assistant" && $0.kind == "text" && !$0.text.isEmpty }?.text
    }

    @MainActor static func handOver(_ item: TerminalInboxItem, to target: TerminalHandoverTarget) async throws {
        var last: String?
        if let session = item.session { last = await lastAgentMessage(of: session, on: item.host) }
        try await send(handoverMessage(for: item, lastMessage: last), to: target.session, on: target.host)
    }

    // MARK: Card

    /// `gitkittie-tasks://new?title=…&body=…`, the link Tasks takes for a new card (the same one Mail's Make Task
    /// opens). Tasks shows its new-task sheet; nothing is saved until the person presses Create there.
    static func cardURL(for item: TerminalInboxItem, lastMessage: String?) -> URL {
        var body = ["\(item.reason).", "Session: \(item.sessionName) on \(item.host.name)" + (item.agent.map { " (\($0.label))" } ?? "") + "."]
        if let since = item.since { body.append("Waiting since \(since.formatted(date: .abbreviated, time: .shortened)).") }
        if let lastMessage = lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !lastMessage.isEmpty {
            body.append("")
            body.append("> " + String(lastMessage.prefix(1500)).replacingOccurrences(of: "\n", with: "\n> "))
        }
        var components = URLComponents()
        components.scheme = "gitkittie-tasks"
        components.host = "new"
        components.queryItems = [URLQueryItem(name: "title", value: "\(item.sessionName): \(item.reason)"),
                                 URLQueryItem(name: "body", value: body.joined(separator: "\n"))]
        // `+` is a space to some form decoders; Foundation leaves it as is, so encode it.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    /// Opens Tasks with a new card for the item. False when no app takes the link.
    @MainActor static func makeCard(for item: TerminalInboxItem) async -> Bool {
        var last: String?
        if let session = item.session { last = await lastAgentMessage(of: session, on: item.host) }
        let url = cardURL(for: item, lastMessage: last)
        #if os(macOS)
        return NSWorkspace.shared.open(url)
        #else
        return await UIApplication.shared.open(url)
        #endif
    }
}

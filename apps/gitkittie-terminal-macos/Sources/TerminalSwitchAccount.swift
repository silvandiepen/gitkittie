import SwiftUI

/// Switching a running agent session to another account on demand, with no limit message: the same copy-and-resume the
/// limit fallback uses (the host does it), so the conversation, folder, model, mode and name carry over.

/// What the host answers after a manual switch.
struct TerminalAccountSwitchResult: Decodable {
    let session: TerminalSession?
    let from: String?
    let to: String?
    let from_title: String?
    let to_title: String?
    /// Both accounts are signed in as the same person, so they share one quota.
    let shared_login: Bool?
    /// True when the agent was working: nothing moved, the host will switch when the task is done.
    let queued: Bool?
    let pending_account_switch: TerminalPendingAccountSwitch?
}

/// A manual switch waiting for the agent to finish its task.
struct TerminalPendingAccountSwitch: Codable, Hashable {
    let to: String
    let to_title: String?
    let queued_at: TimeInterval
}

extension TerminalHTTP {
    /// Continues `session` on another signed-in account of its agent. The host replaces the session and closes the old one.
    static func switchAccount(_ session: TerminalSession, on host: TerminalHost, to account: String) async throws
        -> TerminalAccountSwitchResult {
        struct Body: Encodable {
            let socket: String
            let id: String
            let generation: String
            let action: String
            let to: String
        }
        var request = try request(host.endpoint("session-limit-switch"), hostID: host.id)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(Body(socket: session.socket, id: session.id,
                                                         generation: session.generation, action: "account", to: account))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 90
        let reply: TerminalAccountSwitchResult = try await fetch(request, on: host)
        if reply.queued == true, reply.pending_account_switch != nil { return reply }
        guard reply.session != nil else {
            throw TerminalHostError.detail("The host did not start the session on the other account.")
        }
        return reply
    }

    /// Cancels the switch queued for `session`. Returns whether the host still had one.
    static func cancelQueuedAccountSwitch(_ session: TerminalSession, on host: TerminalHost) async throws {
        struct Body: Encodable {
            let socket: String
            let id: String
            let generation: String
            let action: String
        }
        struct Reply: Decodable { let cancelled: Bool }
        var request = try request(host.endpoint("session-limit-switch"), hostID: host.id)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(Body(socket: session.socket, id: session.id,
                                                         generation: session.generation, action: "cancel_account"))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        let _: Reply = try await fetch(request, on: host)
    }
}

extension TerminalSession {
    /// A session Terminal started (the only kind the host can move between accounts).
    var isStartedByTerminal: Bool {
        backend_name?.range(of: #"^gitkittie-[0-9a-f]{32}$"#, options: .regularExpression) != nil
    }

    /// Whether to offer Switch Account at all: a Claude or Codex session Terminal started, on a host that can switch
    /// and lets this device type in it.
    func offersAccountSwitch(hostSupports: Bool, reachable: Bool) -> Bool {
        hostSupports && reachable && !isLogin && !isNativeITerm && job_id == nil && isStartedByTerminal
            && account != nil && (agent_name == "claude" || agent_name == "codex")
    }

    /// True while the agent is working: a switch chosen now is queued and happens when the task is done.
    var accountSwitchWillQueue: Bool {
        let state = agent_state.flatMap(TerminalAgentState.init(rawValue:))
        return state == .running || state == .needsAttention || (subagents_working ?? 0) > 0 || pending_approval != nil
    }
}

/// One entry of the Switch Account menu.
struct TerminalAccountChoice: Identifiable, Hashable {
    let id: String
    let title: String
    /// "62% left weekly", or "weekly limit used up".
    let detail: String?
    let usedUp: Bool
    let sharesQuota: Bool
    let isCurrent: Bool

    var label: String {
        var parts = [title]
        if let detail { parts.append(detail) }
        if sharesQuota && !isCurrent { parts.append("same login") }
        return parts.joined(separator: " · ")
    }

    /// The signed-in accounts of the session's agent, with the one it runs on marked current.
    static func choices(for session: TerminalSession, in accounts: [TerminalUsageAccount],
                        now: Date = .now) -> [TerminalAccountChoice] {
        guard let agent = session.agent_name else { return [] }
        let same = accounts.filter { $0.agent == agent && $0.state != "signed_out" && $0.state != "not_set_up" }
        let group = same.first { $0.account == session.account }?.quota_group
        return same.map { account in
            let used = TerminalLimitSuggestion.exhausted(account, now: now)
            let detail: String?
            if let used {
                detail = "\(used.label.lowercased()) used up"
            } else if let weekly = account.window(slot: "weekly") {
                detail = weekly.hasEnded ? "100% left weekly" : "\(Int(weekly.remaining.rounded()))% left weekly"
            } else if let worst = account.worstWindow {
                detail = "\(Int(worst.remaining.rounded()))% left \(worst.label.lowercased())"
            } else {
                detail = nil
            }
            return TerminalAccountChoice(id: account.account, title: account.title, detail: detail,
                                         usedUp: used != nil,
                                         sharesQuota: group != nil && account.quota_group == group,
                                         isCurrent: account.account == session.account)
        }
    }
}

/// "Switch Account ›" listing the agent's accounts with what is left on each; the current one is checked.
struct TerminalSwitchAccountMenu: View {
    let session: TerminalSession
    let accounts: [TerminalUsageAccount]
    let switching: Bool
    let choose: (String) -> Void
    let cancelQueued: () -> Void

    var body: some View {
        let choices = TerminalAccountChoice.choices(for: session, in: accounts)
        let queued = session.pending_account_switch
        let header = switching ? "Switching account…"
            : session.accountSwitchWillQueue ? "Switches when the current task is done" : nil
        Menu("Switch Account", systemImage: "arrow.left.arrow.right") {
            if let header { Text(header) }
            ForEach(choices) { choice in
                if choice.isCurrent {
                    Button { } label: { Label(choice.label, systemImage: "checkmark") }.disabled(true)
                } else if queued?.to == choice.id {
                    Button { } label: { Label("\(choice.label) · queued", systemImage: "clock") }.disabled(true)
                } else {
                    Button { choose(choice.id) } label: {
                        if choice.usedUp { Label(choice.label, systemImage: "exclamationmark.triangle") }
                        else { Text(choice.label) }
                    }
                    .disabled(switching)
                }
            }
            if queued != nil {
                Divider()
                Button("Cancel Queued Switch", systemImage: "xmark.circle", action: cancelQueued)
            }
            if choices.count < 2 {
                Text(accounts.isEmpty ? "Loading accounts…" : "No other account is signed in")
            }
        }
        .accessibilityIdentifier("terminal-switch-account")
    }
}

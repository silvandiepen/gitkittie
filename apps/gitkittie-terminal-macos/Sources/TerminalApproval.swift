import Foundation
import Observation
import SwiftUI

/// A permission request an agent is showing right now, as the host read it from the agent's own screen.
/// The host reports it only while the dialog is open, so the card and the sidebar badge follow the host exactly.
struct TerminalApproval: Codable, Hashable, Identifiable {
    struct Choice: Codable, Hashable, Identifiable {
        let id: String
        let label: String
        /// allow, allow_always or deny.
        let kind: String
    }

    let id: String
    let agent: String
    let tool: String
    let summary: String
    let detail: String
    let choices: [Choice]
    /// A denial can carry a note the agent reads (Claude Code's "Tab to amend").
    let note: Bool?

    var agentName: TerminalAgentName? { TerminalAgentName(rawValue: agent) }
    var allow: Choice? { choices.first { $0.kind == "allow" } }
    var allowAlways: Choice? { choices.first { $0.kind == "allow_always" } }
    var deny: Choice? { choices.first { $0.kind == "deny" } }
    var acceptsNote: Bool { note == true && deny != nil }

    var headline: String {
        let name = agentName?.label ?? "The agent"
        return "\(name) wants to \(action)"
    }

    private var action: String {
        switch tool {
        case "Bash": "run a command"
        case "Edit": "edit a file"
        case "Write": "create a file"
        case "Read": "read a file"
        case "WebFetch": "fetch a web page"
        case "WebSearch": "search the web"
        case "MCP": "use a tool"
        case "Permissions": "get more permissions"
        default: "use \(tool)"
        }
    }

    /// What the notification says: the action only, never the command or path.
    var notificationBody: String { headline }

    /// The summary line when it adds something the detail does not already show.
    var distinctSummary: String? {
        let line = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line != detail.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return line
    }
}

extension TerminalSession {
    /// The request this session shows, for a session the app can currently reach.
    func approval(reachable: Bool) -> TerminalApproval? { reachable ? pending_approval : nil }
}

extension TerminalHTTP {
    struct ApprovalAnswer: Decodable {
        let session: TerminalSession
        let choice: String
    }

    /// Answer the agent's request with one of its own choices. This device must hold input on the session.
    /// The host sends keys only while the same request is on screen, and replies once it has gone.
    static func answerApproval(_ session: TerminalSession, on host: TerminalHost, approvalID: String,
                               choice: String, note: String?) async throws -> ApprovalAnswer {
        guard var parts = URLComponents(url: host.endpoint("session-approval", session: session),
                                       resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.scheme = host.url.scheme
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        var body = ["approval_id": approvalID, "choice": choice]
        if let note { body["note"] = note }
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await fetch(request, on: host)
    }
}

/// Answers a request without a session view: attaches, takes input, answers, and lets go.
@MainActor enum TerminalApprovalResponder {
    static func answer(_ session: TerminalSession, on host: TerminalHost, approvalID: String,
                       choice: String) async throws -> TerminalSession {
        let connection = TerminalConnection()
        let attachment = Task { await connection.run(host: host, target: session) }
        defer { attachment.cancel() }
        try await wait("connect to the session") { connection.connected || connection.problem != nil }
        if let problem = connection.problem { throw TerminalHostError.detail(problem) }
        guard connection.mayControl else {
            throw TerminalHostError.detail("This device may not answer for this session.")
        }
        if !connection.youControl {
            connection.takeControl()
            try await wait("take input") { connection.youControl }
        }
        return try await TerminalHTTP.answerApproval(session, on: host, approvalID: approvalID,
                                                     choice: choice, note: nil).session
    }

    private static func wait(_ what: String, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !done() {
            guard Date() < deadline else { throw TerminalHostError.detail("Couldn’t \(what) in time.") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Progress and the last error of an answer being sent from a session's card.
@MainActor @Observable final class TerminalApprovalModel {
    var busy: String?
    var error: String?
    var noting = false
    var note = ""
    /// The answer that was taken, shown in the card while it leaves.
    var outcome: TerminalDockOutcome?
}

/// "Needs approval" in a sidebar row.
struct TerminalApprovalBadge: View {
    var selected = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "hand.raised.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange)
            Text("Needs approval").lineLimit(1).foregroundStyle(selected ? Color.white : Color.primary)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.orange.opacity(selected ? 0.24 : 0.15), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Needs approval")
        .accessibilityIdentifier("terminal-needs-approval")
    }
}

/// The request pinned at the bottom of a session: what the agent wants, and the choices it offers.
struct TerminalApprovalCard: View {
    let approval: TerminalApproval
    let model: TerminalApprovalModel
    /// Why answering is not possible right now, if it is not.
    let unavailable: String?
    var outcome: TerminalDockOutcome?
    let answer: (TerminalApproval.Choice, String?) -> Void
    @State private var confirmingAlways = false

    private var sending: Bool { model.busy != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let name = approval.agentName { TerminalAgentMark(name: name, size: 22) }
                Text(approval.headline).font(.subheadline.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 4)
                if sending { ProgressView().controlSize(.small) }
            }
            if let summary = approval.distinctSummary {
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            if !approval.detail.isEmpty {
                ScrollView(approval.detail.contains("\n") || approval.detail.count > 90 ? .vertical : []) {
                    Text(approval.detail)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 130)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityIdentifier("terminal-approval-detail")
            }
            if let outcome {
                TerminalDockOutcomeRow(outcome: outcome)
            } else {
            if let message = model.error ?? unavailable {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("terminal-approval-error")
            }
            if model.noting, let deny = approval.deny {
                HStack(spacing: 6) {
                    TextField("Tell \(approval.agentName?.label ?? "the agent") what to do instead", text: Bindable(model).note)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { sendNote(deny) }
                        .accessibilityIdentifier("terminal-approval-note")
                    Button("Send") { sendNote(deny) }
                        .buttonStyle(.borderedProminent)
                        .disabled(sending || unavailable != nil || trimmedNote.isEmpty)
                    Button("Cancel") { model.noting = false; model.note = "" }
                        .disabled(sending)
                }
            }
            HStack(spacing: 8) {
                if let deny = approval.deny {
                    Button(role: .destructive) { answer(deny, nil) } label: {
                        Text("Decline").frame(maxWidth: .infinity, minHeight: buttonHeight)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("terminal-approval-decline")
                }
                if let allow = approval.allow {
                    Button { answer(allow, nil) } label: {
                        Text("Approve").frame(maxWidth: .infinity, minHeight: buttonHeight)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("terminal-approval-approve")
                }
            }
            .disabled(sending || unavailable != nil)
            if approval.allowAlways != nil || approval.acceptsNote {
                HStack(spacing: 14) {
                    if approval.allowAlways != nil {
                        Button("Always allow…") { confirmingAlways = true }
                            .accessibilityIdentifier("terminal-approval-always")
                    }
                    if approval.acceptsNote, !model.noting {
                        Button("Decline with a note…") { model.noting = true }
                            .accessibilityIdentifier("terminal-approval-note-button")
                    }
                    Spacer(minLength: 0)
                }
                #if os(macOS)
                .buttonStyle(.link)
                #else
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                #endif
                .font(.caption)
                .disabled(sending || unavailable != nil)
            }
            }
        }
        .terminalFloatingPanel()
        .confirmationDialog("Always allow?", isPresented: $confirmingAlways, titleVisibility: .visible,
                            presenting: approval.allowAlways) { choice in
            Button("Always Allow") { answer(choice, nil) }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text(choice.label)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-approval-card")
    }

    private var buttonHeight: CGFloat {
        #if os(iOS)
        34
        #else
        22
        #endif
    }

    private var trimmedNote: String { model.note.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func sendNote(_ deny: TerminalApproval.Choice) {
        guard !trimmedNote.isEmpty, !sending, unavailable == nil else { return }
        answer(deny, trimmedNote)
    }
}

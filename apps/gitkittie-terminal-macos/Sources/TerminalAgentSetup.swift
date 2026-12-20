import SwiftUI

/// The host's shared agent instructions folder, as the host reports it in its inventory.
struct TerminalAgentInstructions: Codable, Hashable {
    let path: String
    let revision: String?
    let committed_at: TimeInterval?
}

/// What the Agent Setup sheet needs from the host's inventory besides its agents. `apply` hands the
/// refreshed agents back to whoever owns the inventory.
struct AgentSetupContext {
    var instructions: TerminalAgentInstructions?
    var maySetup: Bool
    /// Names of other connected hosts whose instructions folder is at a different revision.
    var differingHosts: [String] = []
    var apply: ([TerminalAgentOption]) -> Void = { _ in }
}

extension TerminalAgentOption {
    /// True when the chosen account (or, for Automatic, any account) is known not to report
    /// activity to Terminal.
    func missingActivityReports(account: String) -> Bool {
        if account.isEmpty { return accounts.contains { $0.hooks == false } }
        return accounts.first { $0.id == account }?.hooks == false
    }
}

enum TerminalSubagentOrder {
    struct Row: Identifiable {
        let agent: TerminalSubagent
        let depth: Int
        var id: String { agent.id }
    }

    /// Rows whose `parent` names another row are listed directly under that row, one level in.
    /// Everything else keeps the host's order. A parent that is missing, or a loop, leaves the row
    /// at the top level, so no row is ever dropped.
    static func rows(_ roster: [TerminalSubagent]) -> [Row] {
        let ids = Set(roster.map(\.id))
        var children: [String: [TerminalSubagent]] = [:]
        var roots: [TerminalSubagent] = []
        for agent in roster {
            if let parent = agent.parent, parent != agent.id, ids.contains(parent) {
                children[parent, default: []].append(agent)
            } else {
                roots.append(agent)
            }
        }
        var result: [Row] = []
        var placed = Set<String>()
        func place(_ agent: TerminalSubagent, depth: Int) {
            guard placed.insert(agent.id).inserted else { return }
            result.append(Row(agent: agent, depth: depth))
            for child in children[agent.id] ?? [] { place(child, depth: 1) }
        }
        for root in roots { place(root, depth: 0) }
        // Rows only reachable through a loop of parents.
        for agent in roster where !placed.contains(agent.id) { place(agent, depth: 0) }
        return result
    }
}

extension TerminalSubagent {
    var headline: String {
        if let task, !task.isEmpty { return task }
        return name
    }

    /// Second line: name, model and, while it works, how long it has been running.
    var detailText: Text? {
        var parts: [String] = []
        if let task, !task.isEmpty { parts.append(name) }
        if let model, !model.isEmpty { parts.append(model) }
        let running = state == TerminalAgentState.running.rawValue ? started.map { Date(timeIntervalSince1970: $0) } : nil
        guard !parts.isEmpty || running != nil else { return nil }
        let prefix = parts.joined(separator: " · ")
        guard let running else { return Text(prefix) }
        return Text("\(prefix)\(prefix.isEmpty ? "" : " · ")\(running, style: .relative)")
    }

    var accessibilitySummary: String {
        var parts = [headline]
        if headline != name { parts.append(name) }
        if let model, !model.isEmpty { parts.append(model) }
        parts.append(statusLabel)
        return parts.joined(separator: ", ")
    }
}

/// The text of one subagent row: the task (or name) with a secondary line beneath.
struct TerminalSubagentText: View {
    let agent: TerminalSubagent

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(agent.headline).lineLimit(1)
            if let detail = agent.detailText {
                detail.font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct AgentSetupView: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let agents: [TerminalAgentOption]
    let context: AgentSetupContext
    /// Called with the refreshed agents, besides `context.apply`.
    var didRefresh: ([TerminalAgentOption]) -> Void = { _ in }

    @State private var refreshed: [TerminalAgentOption]?
    @State private var busy: String?
    @State private var issue: String?

    private struct SetupReply: Decodable { let agents: [TerminalAgentOption] }
    private struct SetupRequest: Encodable {
        let tool: String
        let account: String
        let action: String
    }

    private var shown: [TerminalAgentOption] { refreshed ?? agents }

    var body: some View {
        TerminalSheet(title: "Agent Setup") {
            List {
                Group {
                    instructionsSection
                    ForEach(shown) { agent in
                        Section(agent.name) {
                            ForEach(agent.accounts) { account in accountRows(agent, account) }
                        }
                    }
                    if let busy { Section { ProgressView(busy) } }
                    if let issue { Section { Text(issue).foregroundStyle(.orange) } }
                }.mobileTerminalRows()
            }
        } secondary: {
        } primary: {
            Button("Done") { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #endif
    }

    @ViewBuilder private var instructionsSection: some View {
        Section("Global Instructions") {
            if let folder = context.instructions {
                Text(folder.path).font(.callout.monospaced()).textSelection(.enabled)
                Text(revisionLine(folder)).foregroundStyle(.secondary)
                if !context.differingHosts.isEmpty {
                    Text("\(context.differingHosts.formatted(.list(type: .and, width: .narrow))) has a different revision.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No global instructions folder on this host").foregroundStyle(.secondary)
            }
        }
    }

    private func revisionLine(_ folder: TerminalAgentInstructions) -> String {
        guard let revision = folder.revision else { return "No revision recorded" }
        guard let committed = folder.committed_at else { return "Revision \(revision)" }
        let date = Date(timeIntervalSince1970: committed).formatted(date: .abbreviated, time: .shortened)
        return "Revision \(revision) · committed \(date)"
    }

    @ViewBuilder private func accountRows(_ agent: TerminalAgentOption, _ account: TerminalAgentAccount) -> some View {
        if agent.accounts.count > 1 {
            Text(account.name).font(.subheadline.weight(.semibold))
        }
        statusRow("Reports activity to Terminal", value: account.hooks, on: "On", off: "Off",
                  unknown: "Not checked", action: "hooks", button: "Turn On", agent, account)
        if account.instructions != nil {
            statusRow("Global instructions", value: account.instructions, on: "Linked", off: "Not linked",
                      unknown: "Not checked", action: "instructions", button: "Link", agent, account)
        }
    }

    private func statusRow(_ title: String, value: Bool?, on: String, off: String, unknown: String,
                           action: String, button: String,
                           _ agent: TerminalAgentOption, _ account: TerminalAgentAccount) -> some View {
        LabeledContent {
            HStack(spacing: 10) {
                Text(value == true ? on : value == false ? off : unknown)
                    .foregroundStyle(value == false ? Color.orange : Color.secondary)
                if value == false && context.maySetup {
                    Button(button) { run(action, agent, account) }
                        .disabled(busy != nil)
                        .accessibilityLabel("\(button) \(title) for \(agent.name), \(account.name)")
                }
            }
        } label: {
            Text(title)
        }
    }

    private func run(_ action: String, _ agent: TerminalAgentOption, _ account: TerminalAgentAccount) {
        guard busy == nil else { return }
        busy = action == "hooks" ? "Turning on activity reports…" : "Linking instructions…"
        issue = nil
        Task {
            defer { busy = nil }
            do {
                var request = try TerminalHTTP.request(host.endpoint("agent-setup"), hostID: host.id)
                request.httpMethod = "POST"
                request.httpBody = try JSONEncoder().encode(SetupRequest(tool: agent.id, account: account.id, action: action))
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let reply: SetupReply = try await TerminalHTTP.fetch(request, on: host)
                refreshed = reply.agents
                context.apply(reply.agents)
                didRefresh(reply.agents)
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

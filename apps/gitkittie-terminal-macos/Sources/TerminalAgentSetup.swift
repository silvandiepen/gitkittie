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
    var autoRestore = false
    var mayEditHostSettings = false
    var unattendedRestart: TerminalUnattendedRestart?
    /// Where the host puts session worktrees, whether that was chosen, and the default.
    var worktreeRoot: String?
    var worktreeRootCustom = false
    var worktreeRootDefault: String?
    var applyWorktreeRoot: (String, Bool) -> Void = { _, _ in }
    var applyAutoRestore: (Bool) -> Void = { _ in }
    /// Each account's fallback ("claude/.claude-work") and how a change is handed back to the inventory.
    var accountFallbacks: [String: TerminalAccountFallback] = [:]
    var applyAccountFallbacks: ([String: TerminalAccountFallback]) -> Void = { _ in }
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
    @State private var autoRestore: Bool?
    @State private var worktreeRoot = ""
    @State private var worktreeRootLoaded = false
    @State private var savedWorktreeRoot: (root: String, custom: Bool)?
    @State private var savedFallbacks: [String: TerminalAccountFallback]?
    @State private var fallbackTarget: FallbackTarget?

    private struct FallbackTarget: Identifiable {
        let agent: TerminalAgentOption
        let account: TerminalAgentAccount
        var id: String { "\(agent.id)/\(account.id)" }
    }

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
                // What is happening and what went wrong come first: below a long list they were never seen.
                if let busy { Section { ProgressView(busy) } }
                if let issue {
                    Section {
                        Label(issue, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                if !context.maySetup {
                    Section {
                        Label("This device may look at the setup but not change it. Turn things on from Terminal on that Mac, or from a device allowed to manage it.",
                              systemImage: "lock")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                instructionsSection
                restartSection
                worktreeSection
                ForEach(shown) { agent in
                    Section(agent.name) {
                        ForEach(agent.accounts) { account in accountRows(agent, account) }
                    }
                }
            }
        } secondary: {
        } primary: {
            Button("Done") { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #endif
        .sheet(item: $fallbackTarget) { target in
            AccountFallbackSheet(
                host: host, key: target.id, accountTitle: target.account.name,
                choices: target.agent.accounts.filter { $0.id != target.account.id }
                    .map { AccountFallbackSheet.Choice(id: $0.id, title: "\(target.agent.name) \($0.name)") },
                current: fallbacks[target.id], canEdit: context.mayEditHostSettings) { settings in
                savedFallbacks = settings
                context.applyAccountFallbacks(settings)
            }
        }
    }

    private var fallbacks: [String: TerminalAccountFallback] { savedFallbacks ?? context.accountFallbacks }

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

    @ViewBuilder private var restartSection: some View {
        Section("After a Restart") {
            Toggle(isOn: Binding(get: { autoRestore ?? context.autoRestore }, set: setAutoRestore)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Restore Sessions Automatically")
                    Text("Reopens the sessions that were running, with their agent conversations. Nothing is sent to the agents.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!context.mayEditHostSettings || busy != nil)
            if let warning = context.unattendedRestart?.warning {
                Text(warning).font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private var chosenWorktreeRoot: String {
        let custom = savedWorktreeRoot?.custom ?? context.worktreeRootCustom
        return custom ? savedWorktreeRoot?.root ?? context.worktreeRoot ?? "" : ""
    }

    @ViewBuilder private var worktreeSection: some View {
        if context.worktreeRootDefault != nil {
            Section("Worktrees") {
                TextField("Location", text: $worktreeRoot, prompt: Text(context.worktreeRootDefault ?? ""))
                    .font(.body.monospaced())
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .disabled(!context.mayEditHostSettings || busy != nil)
                    .onAppear {
                        if !worktreeRootLoaded {
                            worktreeRoot = chosenWorktreeRoot
                            worktreeRootLoaded = true
                        }
                    }
                    .onSubmit { saveWorktreeRoot(worktreeRoot) }
                    .accessibilityIdentifier("worktree-location")
                Text("A session started with its own worktree gets a folder here, named after the repository and the branch. Leave it empty to use \(context.worktreeRootDefault ?? "the default").")
                    .font(.caption).foregroundStyle(.secondary)
                if context.mayEditHostSettings {
                    HStack {
                        Button("Save Location") { saveWorktreeRoot(worktreeRoot) }
                            .disabled(busy != nil || worktreeRoot == chosenWorktreeRoot)
                        if !chosenWorktreeRoot.isEmpty {
                            Button("Use Default") { worktreeRoot = ""; saveWorktreeRoot("") }.disabled(busy != nil)
                        }
                    }
                } else {
                    Text("Only a device that manages this host can change it.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func saveWorktreeRoot(_ path: String) {
        guard busy == nil, context.mayEditHostSettings else { return }
        busy = "Saving…"
        issue = nil
        Task {
            defer { busy = nil }
            do {
                let saved = try await TerminalHTTP.saveWorktreeRoot(path.trimmingCharacters(in: .whitespacesAndNewlines), on: host)
                context.applyWorktreeRoot(saved.root, saved.custom)
                savedWorktreeRoot = saved
                worktreeRoot = saved.custom ? saved.root : ""
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    private func setAutoRestore(_ enabled: Bool) {
        guard busy == nil else { return }
        busy = "Saving…"
        issue = nil
        Task {
            defer { busy = nil }
            do {
                let saved = try await TerminalHTTP.saveAutoRestore(enabled, on: host)
                autoRestore = saved
                context.applyAutoRestore(saved)
            } catch {
                issue = error.localizedDescription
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
        if account.usage != nil {
            statusRow("Usage Limits", value: account.usage, on: "On", off: "Off",
                      unknown: "Not checked", action: "usage", button: "Turn On", agent, account)
            if account.usage == true {
                HStack {
                    Text("Limits appear after Claude's next reply on this account.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if context.maySetup {
                        Button("Turn Off") { run("usage-remove", agent, account) }
                            .disabled(busy != nil)
                            .accessibilityLabel("Turn off Usage Limits for \(agent.name), \(account.name)")
                    }
                }
            }
        } else if agent.id == "claude" {
            // An older host does not report this at all: say so, instead of leaving the row out.
            LabeledContent("Usage Limits") {
                Text("Update Terminal on this host").foregroundStyle(.secondary)
            }
        }
        if account.instructions != nil {
            statusRow("Global instructions", value: account.instructions, on: "Linked", off: "Not linked",
                      unknown: "Not checked", action: "instructions", button: "Link", agent, account)
        }
        if agent.accounts.count > 1 { fallbackRow(agent, account) }
    }

    /// What this account does when its limit runs out, and the way to change it.
    private func fallbackRow(_ agent: TerminalAgentOption, _ account: TerminalAgentAccount) -> some View {
        let setting = fallbacks["\(agent.id)/\(account.id)"]
        let titles = (setting?.to ?? []).map { id in
            agent.accounts.first { $0.id == id }.map { "\(agent.name) \($0.name)" } ?? id
        }
        return LabeledContent {
            HStack(spacing: 10) {
                Text(setting?.summary(titles: titles) ?? "Off")
                    .foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                Button(context.mayEditHostSettings ? "Edit" : "View") {
                    fallbackTarget = FallbackTarget(agent: agent, account: account)
                }
                .disabled(busy != nil)
                .accessibilityLabel("Fallback for \(agent.name), \(account.name)")
            }
        } label: {
            Text("Fallback")
        }
        .accessibilityIdentifier("fallback-row")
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
        switch action {
        case "hooks": busy = "Turning on activity reports…"
        case "usage": busy = "Turning on usage limits…"
        case "usage-remove": busy = "Turning off usage limits…"
        default: busy = "Linking instructions…"
        }
        issue = nil
        Task {
            defer { busy = nil }
            do {
                var request = try TerminalHTTP.request(host.endpoint("agent-setup"), hostID: host.id)
                request.httpMethod = "POST"
                request.httpBody = try JSONEncoder().encode(SetupRequest(tool: agent.id, account: account.id, action: action))
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let reply: SetupReply = try await TerminalHTTP.fetch(request, on: host)
                // The reply carries no names or flags; they stay as the inventory gave them.
                let options = reply.agents.map { option in
                    var kept = option
                    kept.info = agents.first { $0.id == option.id }?.info
                    return kept
                }
                refreshed = options
                context.apply(options)
                didRefresh(options)
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

import SwiftUI

/// How a running agent session's permission mode and model look and are named in the app.
enum TerminalAgentPermission {
    static func label(_ id: String, agent: TerminalAgentName?) -> String {
        switch id {
        case "plan": "Plan"
        case "manual": agent == .codex ? "Ask" : "Manual"
        case "accept-edits": "Accept Edits"
        case "auto": "Auto"
        case "bypass": "Bypass"
        case "read-only": "Read Only"
        case "ask": "Ask"
        default: id
        }
    }

    /// The name in the picker, with what each mode does.
    static func detail(_ id: String, agent: TerminalAgentName?) -> String {
        switch id {
        case "plan": "Plan only, no edits"
        case "manual": "Ask before every action"
        case "accept-edits": "Edit freely, ask for commands"
        case "auto": agent == .codex ? "Auto (Approve for Me)" : "Auto"
        case "bypass": agent == .codex ? "Full Access" : "Skip All Permissions"
        case "read-only": "Read Only"
        case "ask": "Ask for Approval"
        default: id
        }
    }

    static func icon(_ id: String) -> String {
        switch id {
        case "plan": "list.bullet.clipboard"
        case "manual", "ask": "hand.raised"
        case "accept-edits": "pencil"
        case "auto": "sparkles"
        case "bypass": "exclamationmark.shield"
        case "read-only": "eye"
        default: "questionmark.circle"
        }
    }

    /// Modes that deserve a warning on the sidebar row: the agent acts without asking.
    static func isRisky(_ id: String) -> Bool { id == "bypass" }

    static func tint(_ id: String) -> Color {
        switch id {
        case "plan", "read-only": .blue
        case "manual", "ask": .gray
        case "accept-edits": .green
        case "auto": .purple
        case "bypass": .red
        default: .secondary
        }
    }

    /// The modes to offer for a session. Claude Code reaches Bypass only when it was started allowing it, so the
    /// host can never promise it: it is listed only while it is the current mode.
    static func choices(agent: TerminalAgentName?, current: String?, options: TerminalAgentOption?) -> [String] {
        let known: [String] = switch agent {
        case .claude: ["plan", "manual", "accept-edits", "auto", "bypass"]
        case .codex: ["read-only", "ask", "auto", "bypass"]
        default: []
        }
        return known.filter { id in
            guard options?.permissions.contains(id) ?? true else { return false }
            return !(agent == .claude && id == "bypass" && current != "bypass")
        }
    }
}

extension TerminalSession {
    /// A session can have its mode changed when a supported agent runs in an ordinary tmux session.
    var supportsAgentMode: Bool { offersAgentMode(options: nil) }

    /// The same, judged by the feature flags the host reported for the agent when this device has them.
    func offersAgentMode(options: TerminalAgentOption?) -> Bool {
        guard !isLogin, !isNativeITerm, job_id == nil, let name = agentActivity?.name else { return false }
        return (options?.capabilities ?? name.builtinCapabilities).mode
    }

    var agentPermissionLabel: String? {
        agent_permission.map { TerminalAgentPermission.label($0, agent: agentActivity?.name) }
    }

    /// Where the mode was learned, in words, for the one case worth a caveat.
    var agentPermissionCaveat: String? {
        switch agent_permission_source {
        case "launch": "Shown as the session was started or last switched here. This agent does not show its mode on screen."
        case "hook": "Reported by the agent's last event; it may be out of date."
        default: nil
        }
    }
}

/// A compact chip with the session's current permission mode. Tapping it opens the mode panel.
struct TerminalAgentModeChip: View {
    let session: TerminalSession
    let busy: Bool
    let action: () -> Void

    var body: some View {
        if session.supportsAgentMode, let id = session.agent_permission, let label = session.agentPermissionLabel {
            Button(action: action) {
                HStack(spacing: 4) {
                    if busy {
                        ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 11, height: 11)
                    } else {
                        Image(systemName: TerminalAgentPermission.icon(id)).font(.system(size: 9, weight: .semibold))
                    }
                    Text(label).lineLimit(1)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(TerminalAgentPermission.tint(id))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(TerminalAgentPermission.tint(id).opacity(0.15), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(session.agentPermissionCaveat ?? "Permission mode: \(label). Click to change the mode or model.")
            .accessibilityLabel("Permission mode")
            .accessibilityValue(label)
            .accessibilityHint("Opens the mode and model choices")
            .accessibilityIdentifier("terminal-agent-mode")
        }
    }
}

/// A small warning for a sidebar row whose agent runs without asking (Bypass, Full Access). Other modes show nothing
/// there: they are in the session's mode menu. VoiceOver reads the mode from the row itself.
struct TerminalAgentModeBadge: View {
    let session: TerminalSession

    var body: some View {
        if session.supportsAgentMode, let id = session.agent_permission, TerminalAgentPermission.isRisky(id),
           let label = session.agentPermissionLabel {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
                .help("Permission mode: \(label)")
                .accessibilityHidden(true)
        }
    }
}

/// What a mode or model change is doing, and how the last one ended. Only the host's confirmed state changes the
/// session; this holds progress and the error.
@MainActor @Observable final class TerminalAgentModeModel {
    var busy: String?
    var error: String?
}

/// The mode and model choices for one running session. Choosing starts the change; the checkmarks follow the
/// session as the host reports it.
struct TerminalAgentModePanel: View {
    let session: TerminalSession
    let options: TerminalAgentOption?
    let model: TerminalAgentModeModel
    /// Why changes are unavailable now (view only, disconnected), or nil.
    let unavailable: String?
    let change: (_ permission: String?, _ model: String?) -> Void
    @State private var confirmingBypass = false
    @State private var customModel = ""
    @Environment(\.dismiss) private var dismiss

    private var agent: TerminalAgentName? { session.agentActivity?.name }
    private var permissions: [String] {
        TerminalAgentPermission.choices(agent: agent, current: session.agent_permission, options: options)
    }
    private var models: [String] {
        var found = options?.models ?? []
        if agent == .claude { found = found.filter { !$0.isEmpty } }
        return found
    }
    private var disabled: Bool { model.busy != nil || unavailable != nil }

    var body: some View {
        NavigationStack {
            Form {
                if let unavailable { Section { Text(unavailable).foregroundStyle(.secondary) } }
                Section("Permission Mode") {
                    ForEach(permissions, id: \.self) { id in
                        Button {
                            if id == "bypass" { confirmingBypass = true } else { change(id, nil) }
                        } label: {
                            HStack {
                                Label(TerminalAgentPermission.detail(id, agent: agent), systemImage: TerminalAgentPermission.icon(id))
                                    .foregroundStyle(TerminalAgentPermission.tint(id))
                                Spacer()
                                if model.busy == id { ProgressView().controlSize(.small) }
                                else if session.agent_permission == id { Image(systemName: "checkmark").foregroundStyle(.primary) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                        .accessibilityAddTraits(session.agent_permission == id ? .isSelected : [])
                    }
                    if let caveat = session.agentPermissionCaveat {
                        Text(caveat).font(.caption).foregroundStyle(.secondary)
                    }
                    if agent == .claude, session.agent_permission != "bypass" {
                        Text("Skip All Permissions can only be reached when the session was started with it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Model") {
                    if let label = session.agent_model_label {
                        LabeledContent("Current", value: label)
                    }
                    ForEach(models, id: \.self) { name in
                        Button {
                            change(nil, name)
                        } label: {
                            HStack {
                                Text(name.capitalized)
                                Spacer()
                                if model.busy == name { ProgressView().controlSize(.small) }
                                else if session.agent_model == name { Image(systemName: "checkmark") }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                    }
                    if agent == .codex {
                        HStack {
                            TextField("Model name", text: $customModel)
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                            Button("Switch") { change(nil, customModel.trimmingCharacters(in: .whitespaces)) }
                                .disabled(disabled || customModel.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    Text("The agent must be waiting at an empty prompt to change its model.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let busy = model.busy {
                    Section { HStack { ProgressView().controlSize(.small); Text("Switching to \(permissions.contains(busy) ? TerminalAgentPermission.label(busy, agent: agent) : busy)…") } }
                }
                if let error = model.error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("\(agent?.label ?? "Agent") Mode")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Skip all permissions?", isPresented: $confirmingBypass, titleVisibility: .visible) {
                Button("Skip All Permissions", role: .destructive) { change("bypass", nil) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The agent will run commands and edit files without asking.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 440)
        #endif
    }
}

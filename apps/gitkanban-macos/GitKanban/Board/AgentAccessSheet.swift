import AppKit
import GitKanbanKit
import SwiftUI

/// Let agents on this Mac work with the boards through the app, so they need no copy of
/// the repository: turn it on, copy the command, run it once in the agent.
struct AgentAccessSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var isOn = false
    @State private var isWorking = false
    @State private var token = ""
    @State private var copied: String?
    @State private var installedLink: URL?
    @State private var installError: String?

    /// HTTP avoids asking command-line agents to execute a file inside the sandboxed app container.
    private var claudeCommand: String {
        "claude mcp add --transport http --scope user tasks \"\(model.agentServerURL)\" --header \"Authorization: Bearer \(token)\""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agent Access").font(.headline)
                Text("Agents on this Mac can read and change your boards through the app. They don't need the repository on disk; the app fetches what they ask for and writes their changes straight to it.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("Let agents connect", isOn: Binding(
                get: { isOn },
                set: { newValue in
                    isOn = newValue
                    isWorking = true
                    Task {
                        await model.setAgentAccess(newValue)
                        token = newValue ? model.agentToken() : ""
                        isWorking = false
                    }
                }
            ))
            .disabled(isWorking)

            if isOn {
                if let error = model.agentServerError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.red)
                } else if model.agentServerPort != nil {
                    Label("Listening on this Mac only, at \(model.agentServerURL)", systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Connect Claude Code").font(.subheadline.weight(.medium))
                    Text("Run this once in a terminal. Tasks must be open while the agent is connected.")
                        .font(.caption).foregroundStyle(.secondary)
                    copyRow(claudeCommand, label: "Copy Command", key: "command")
                    Text("Health check: nc -z 127.0.0.1 \(model.agentServerPort ?? model.agentPort)")
                        .font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Other agents").font(.subheadline.weight(.medium))
                    Text("Use an HTTP MCP server with this address and header. Tasks must already be open while connected.")
                        .font(.caption).foregroundStyle(.secondary)
                    copyRow(model.agentServerURL, label: "Copy Address", key: "url")
                    copyRow("Authorization: Bearer \(token)", label: "Copy Header", key: "header")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Command-line tool").font(.subheadline.weight(.medium))
                    Text("`tasks` does from a terminal what the agent tools do (`tasks list`, `tasks show GKM-12`, `tasks update …`), for agents without the tools and for you. It comes with this app and is updated with it.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Install Command-Line Tool…") { installCommandLineTool() }
                            .controlSize(.small)
                            .disabled(CommandLineTool.bundled() == nil)
                        if let installedLink {
                            Label("Installed as \(installedLink.path)", systemImage: "checkmark.circle.fill")
                                .font(.caption).foregroundStyle(.green)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if let installError {
                        Label(installError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let installedLink, let line = CommandLineTool.pathLine(for: installedLink.deletingLastPathComponent()) {
                        Text("If your terminal says “command not found”, add this line to ~/.zshrc (or your shell's startup file) and open a new window:")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        copyRow(line, label: "Copy Line", key: "path")
                    }
                }

                HStack {
                    Button("New Token") {
                        isWorking = true
                        Task {
                            await model.resetAgentToken()
                            token = model.agentToken()
                            isWorking = false
                        }
                    }
                    .disabled(isWorking)
                    Text("Locks out agents set up with the address and header. Agents using the command are not affected.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Tell your agents about Tasks")
                        .font(.subheadline.weight(.medium))
                    Text("Paste this into your agent's instructions (CLAUDE.md or AGENTS.md). It tells every session to read the guide first (`tasks guide`, or the get_agent_guide tool), which has the rest: how to reach the boards, the card lifecycle, reviews, every command and tool.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        Text(model.agentPrompt)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 110)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityIdentifier("agentPrompt")
                    HStack {
                        Text("For an agent with neither the command nor the tools, paste the full guide instead.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(copied == "guide" ? "Copied" : "Copy Full Guide") {
                            Platform.copy(model.agentGuide)
                            copied = "guide"
                        }
                        .controlSize(.small)
                        .accessibilityIdentifier("copyFullGuide")
                        Button(copied == "prompt" ? "Copied" : "Copy Prompt") {
                            Platform.copy(model.agentPrompt)
                            copied = "prompt"
                        }
                        .controlSize(.small)
                    }
                }

                Text("Agents see the boards in your sidebar and can create, change, move and claim cards on them.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            isOn = model.agentAccessEnabled
            token = isOn ? model.agentToken() : ""
        }
    }

    /// Ask where to put the command (normally ~/.local/bin; the app may only write where the
    /// person points it), then link it to the copy inside this app.
    private func installCommandLineTool() {
        installError = nil
        guard let tool = CommandLineTool.bundled() else {
            installError = CommandLineTool.InstallError.notBundled.localizedDescription
            return
        }
        let suggested = CommandLineTool.suggestedFolder
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Install Here"
        panel.message = "Choose the folder for the tasks command: normally \(suggested.path.replacingOccurrences(of: CommandLineTool.home.path, with: "~")). Create it with New Folder when it is not there yet."
        let manager = FileManager.default
        panel.directoryURL = [suggested, suggested.deletingLastPathComponent(), CommandLineTool.home]
            .first { manager.fileExists(atPath: $0.path) }
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        do {
            installedLink = try CommandLineTool.install(tool, into: folder)
        } catch {
            installError = error.localizedDescription
        }
    }

    /// A line of text to copy, shown shortened; the token is never laid out in full.
    private func copyRow(_ text: String, label: String, key: String) -> some View {
        HStack(spacing: 8) {
            Text(text.replacingOccurrences(of: token, with: token.isEmpty ? "" : String(token.prefix(6)) + "…"))
                .font(.caption.monospaced())
                .lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
            Button(copied == key ? "Copied" : label) {
                Platform.copy(text)
                copied = key
            }
            .controlSize(.small)
        }
    }
}

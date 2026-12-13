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

    private var bridgeCommand: String {
        let path = model.agentBridgeScript.path.replacingOccurrences(of: "'", with: "'\\''")
        return "/bin/bash '\(path)'"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Agent Access").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 8) {
                Label("Tasks · Read, create, and move cards", systemImage: "checklist")
                Label("Reviews · Request feedback and act on decisions", systemImage: "checkmark.seal")
                Label("Updates · Post progress, questions, and blockers", systemImage: "bolt.horizontal")
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            Toggle("Allow agents on this Mac", isOn: Binding(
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
                    Label("Ready · This Mac only", systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Connect an agent").font(.headline)
                    Text("Copy its command and run it once in Terminal.")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        copyButton("Copy Codex Command", key: "codex", text: "codex mcp add tasks -- \(bridgeCommand)")
                        copyButton("Copy Claude Code Command", key: "claude", text: "claude mcp add --scope user tasks -- \(bridgeCommand)")
                    }
                }

                HStack {
                    copyButton("Copy Agent Instructions", key: "prompt", text: model.agentPrompt)
                        .accessibilityIdentifier("agentPrompt")
                    copyButton("Copy Full Guide", key: "guide", text: model.agentGuide)
                        .accessibilityIdentifier("copyFullGuide")
                }

                DisclosureGroup("Other clients and command-line setup") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            copyButton("Copy MCP Address", key: "url", text: model.agentServerURL)
                            copyButton("Copy Authorization Header", key: "header", text: "Authorization: Bearer \(token)")
                            Button("Rotate Token") { rotateToken() }.disabled(isWorking)
                        }
                        if let installedLink {
                            Label(installedLink.path, systemImage: "checkmark.circle.fill")
                                .font(.caption).foregroundStyle(.green)
                            if let line = CommandLineTool.pathLine(for: installedLink.deletingLastPathComponent()) {
                                copyButton("Copy Shell PATH Setup", key: "path", text: line)
                            }
                        } else {
                            Button("Install Command-Line Tool…") { installCommandLineTool() }
                                .disabled(CommandLineTool.bundled() == nil)
                        }
                        if let installError {
                            Label(installError, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(.red)
                        }
                    }
                    .padding(.top, 10)
                }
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

    private func rotateToken() {
        isWorking = true
        Task {
            await model.resetAgentToken()
            token = model.agentToken()
            isWorking = false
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

    private func copyButton(_ label: String, key: String, text: String) -> some View {
        Button(copied == key ? "Copied" : label) {
            Platform.copy(text)
            copied = key
        }
        .controlSize(.small)
    }
}

import SwiftUI

struct LastTerminalRestart: Codable {
    static let storageKey = "terminal.last-restart"
    let hostID: UUID
    let session: TerminalSession
}

struct TerminalPane: Decodable, Identifiable {
    let id: String
    let pid: Int
    let exited: Bool
    let exited_at: String
    let index: Int
    let window: String
    let program: String
    let directory: String
}

struct TerminalPanes: Decodable {
    let panes: [TerminalPane]
    let shell: String
    let profile: String?
    let native_fingerprint: String?
    let native_custom_command: Bool?
}

struct PaneRestartRequest: Codable {
    let request_id: UUID
    let socket: String
    let session: String
    let generation: String
    let pane: String
    let pid: Int
    let exited_at: String
    let directory: String
    let shell: String
    let program: String
    let force_after: UUID?
    let native_fingerprint: String?
    let native_custom_command: Bool?

    init(terminal: TerminalSession, pane: TerminalPane, inventory: TerminalPanes) {
        request_id = UUID()
        socket = terminal.socket
        session = terminal.id
        generation = terminal.generation
        self.pane = pane.id
        pid = pane.pid
        exited_at = pane.exited_at
        directory = pane.directory
        shell = inventory.shell
        program = pane.program
        force_after = nil
        native_fingerprint = inventory.native_fingerprint
        native_custom_command = inventory.native_custom_command
    }

    func force() -> Self {
        Self(request_id: UUID(), socket: socket, session: session, generation: generation, pane: pane,
             pid: pid, exited_at: exited_at, directory: directory, shell: shell, program: program,
             force_after: request_id)
    }

    private init(request_id: UUID, socket: String, session: String, generation: String, pane: String,
                 pid: Int, exited_at: String, directory: String, shell: String, program: String, force_after: UUID?) {
        self.request_id = request_id
        self.socket = socket
        self.session = session
        self.generation = generation
        self.pane = pane
        self.pid = pid
        self.exited_at = exited_at
        self.directory = directory
        self.shell = shell
        self.program = program
        self.force_after = force_after
        native_fingerprint = nil
        native_custom_command = nil
    }
}

struct PaneRestartOutcome: Codable {
    let state: String
    let message: String
    let pid: Int?
    let exit_status: Int?
    let replacement: TerminalSession?
}

extension TerminalHTTP {
    static func panes(on host: TerminalHost, in session: TerminalSession) async throws -> TerminalPanes {
        let endpoint = host.endpoint("panes")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        components.queryItems = [
            URLQueryItem(name: "socket", value: session.socket),
            URLQueryItem(name: "id", value: session.id),
            URLQueryItem(name: "generation", value: session.generation)
        ]
        guard let url = components.url else { throw TerminalHostError.invalidAddress }
        return try await fetch(request(url, hostID: host.id), on: host)
    }

    static func restart(_ restart: PaneRestartRequest, on host: TerminalHost) async throws -> PaneRestartOutcome {
        var message = try request(restartEndpoint(host), hostID: host.id)
        message.httpMethod = "POST"
        message.httpBody = try JSONEncoder().encode(restart)
        message.setValue("application/json", forHTTPHeaderField: "Content-Type")
        message.timeoutInterval = 20
        return try await fetch(message, on: host)
    }

    static func restartStatus(_ id: UUID, on host: TerminalHost) async throws -> PaneRestartOutcome {
        try await fetch(request(restartEndpoint(host).appendingPathComponent(id.uuidString), hostID: host.id), on: host)
    }

    private static func restartEndpoint(_ host: TerminalHost) -> URL {
        host.endpoint("panes").appendingPathComponent("restart")
    }

}

private struct RestartHistory: Codable {
    var request: PaneRestartRequest?
    var result: PaneRestartOutcome?
}

struct RestartPaneView: View {
    let host: TerminalHost
    let terminal: TerminalSession
    let onReplacement: (TerminalSession) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage private var history: Data
    @AppStorage(LastTerminalRestart.storageKey) private var lastRestart = Data()
    @State private var inventory: TerminalPanes?
    @State private var confirmation: PaneRestartRequest?
    @State private var previous = RestartHistory()
    @State private var inProgress = false
    @State private var issue: String?

    init(host: TerminalHost, terminal: TerminalSession, onReplacement: @escaping (TerminalSession) -> Void) {
        self.host = host
        self.terminal = terminal
        self.onReplacement = onReplacement
        let key = ([host.id.uuidString] + terminal.stableIdentity).joined(separator: "/")
        _history = AppStorage(wrappedValue: Data(), "terminal.restart/\(key)")
    }

    var body: some View {
        TerminalSheet(title: "Restart a Pane") {
            Form {
                Group {
                    Section {
                        Text(host.name)
                        Text(terminal.name)
                        if let profile = inventory?.profile { Text("iTerm2 profile · \(profile)").foregroundStyle(.secondary) }
                    }
                    Section(terminal.isNativeITerm ? "Selected Pane" : "Panes") {
                        if let inventory {
                            ForEach(inventory.panes) { pane in
                                Button {
                                    confirmation = PaneRestartRequest(terminal: terminal, pane: pane, inventory: inventory)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(terminal.isNativeITerm ? inventory.shell : "\(pane.window) · Pane \(pane.index)")
                                            Text(pane.exited ? "Exited" : "\(pane.program) · PID \(String(pane.pid))")
                                                .foregroundStyle(.secondary)
                                            Text(pane.directory).font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .accessibilityHidden(true)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(inProgress || inventory.shell.isEmpty ||
                                          (!terminal.isNativeITerm && pane.directory.isEmpty) ||
                                          previous.result?.replacement != nil)
                            }
                        } else if issue == nil && previous.request == nil {
                            ProgressView()
                        }
                    }
                    if let result = previous.result {
                        Section("Last restart") {
                            Text(result.message)
                            if result.state == "restarted", let pid = result.pid {
                                let prefix = previous.request?.native_custom_command == true ? "Process PID" : "Shell PID"
                                Text("\(prefix) \(String(pid))").foregroundStyle(.secondary)
                            }
                            if let status = result.exit_status {
                                Text("Previous exit status \(status)").foregroundStyle(.secondary)
                            }
                            if let replacement = result.replacement {
                                Button("Open Replacement", systemImage: "terminal") {
                                    onReplacement(replacement)
                                    dismiss()
                                }
                            }
                            if let pending = previous.request {
                                if result.state == "waiting" {
                                    Button("Force Restart", role: .destructive) { confirmation = pending.force() }
                                        .disabled(inProgress)
                                } else if result.state == "running" {
                                    Button("Check Restart Result") { check(pending) }.disabled(inProgress)
                                } else if result.state == "unrecorded" {
                                    Button("Retry Restart…") { confirmation = pending }.disabled(inProgress)
                                }
                            }
                        }
                    } else if let pending = previous.request, !inProgress {
                        Button("Check Restart Result") { check(pending) }
                    }
                    if inProgress { ProgressView("Restarting pane…") }
                    if let issue { Text(issue).foregroundStyle(.orange) }
                }.mobileTerminalRows()
            }
            .formStyle(.grouped)
        } secondary: {
        } primary: {
            Button("Done") { dismiss() }.disabled(inProgress)
        }
        .alert(
            confirmationTitle,
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            presenting: confirmation
        ) { request in
            Button("Cancel", role: .cancel) {}
            Button(restartButtonTitle(for: request), role: .destructive) {
                submit(request)
            }
        } message: { request in
            if request.native_custom_command == false {
                Text("iTerm2 will stop \(request.program) on \(host.name) immediately and start a fresh login shell. Commands run in the old shell must be started again.")
            } else if terminal.isNativeITerm {
                Text("iTerm2 will stop \(request.program) on \(host.name) immediately and run the original profile again.")
            } else {
                Text(request.pid == 0
                     ? "Launch \(request.shell) in \(request.directory) on \(host.name)."
                     : "Stop \(request.program) (PID \(String(request.pid))) on \(host.name) and launch \(request.shell) in \(request.directory).")
            }
        }
        .task {
            previous = (try? JSONDecoder().decode(RestartHistory.self, from: history)) ?? RestartHistory()
            if !terminal.isNativeITerm || previous.request == nil ||
                (previous.result?.replacement == nil && previous.result?.state != nil &&
                 previous.result?.state != "running") {
                await loadPanes()
            }
        }
        #if os(macOS)
        .frame(minWidth: 490, minHeight: 350)
        #endif
    }

    private var confirmationTitle: String {
        if terminal.isNativeITerm {
            return confirmation?.native_custom_command == false ? "Restart Shell?" : "Restart iTerm2 Pane?"
        }
        return confirmation?.force_after == nil ? "Restart as Shell?" : "Force Restart as Shell?"
    }

    private func restartButtonTitle(for request: PaneRestartRequest) -> String {
        if request.force_after != nil { return "Force Restart" }
        if request.native_custom_command == false { return "Restart Shell" }
        return "Restart"
    }

    private func loadPanes() async {
        do { inventory = try await TerminalHTTP.panes(on: host, in: terminal) }
        catch { issue = error.localizedDescription }
    }

    private func submit(_ request: PaneRestartRequest) {
        guard !inProgress else { return }
        issue = nil
        inProgress = true
        previous = RestartHistory(request: request)
        if let reference = try? JSONEncoder().encode(LastTerminalRestart(hostID: host.id, session: terminal)) {
            lastRestart = reference
        }
        saveHistory()
        Task {
            defer { inProgress = false }
            do {
                let result = try await TerminalHTTP.restart(request, on: host)
                await apply(result)
            } catch { issue = error.localizedDescription }
        }
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(previous) { history = data }
    }

    private func check(_ request: PaneRestartRequest) {
        guard !inProgress else { return }
        issue = nil
        inProgress = true
        Task {
            defer { inProgress = false }
            do {
                let result = try await TerminalHTTP.restartStatus(request.request_id, on: host)
                await apply(result)
            } catch { issue = error.localizedDescription }
        }
    }

    private func apply(_ result: PaneRestartOutcome) async {
        previous.result = result
        saveHistory()
        if let replacement = result.replacement { onReplacement(replacement) }
        else if result.state != "running" { await loadPanes() }
    }
}

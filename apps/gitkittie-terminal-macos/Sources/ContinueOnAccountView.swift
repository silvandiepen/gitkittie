import SwiftUI

/// Continue a Claude Code session on another signed-in account of the same host.
struct ContinueOnAccountView: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let session: TerminalSession
    let accounts: [TerminalAgentAccount]
    let continued: (TerminalSession) -> Void
    @State private var chosen: String?
    @State private var working = false
    @State private var issue: String?
    // One ID per attempt, so a retry after a lost reply never starts a second session.
    @State private var requestID = UUID()

    private var choices: [TerminalAgentAccount] { accounts.filter { $0.id != session.account } }
    private var selected: String? { chosen ?? choices.first?.id }

    var body: some View {
        TerminalSheet(title: "Continue on Another Account") {
            VStack(alignment: .leading, spacing: 12) {
                if let current = accounts.first(where: { $0.id == session.account }) {
                    Text("Now on \(current.name)").font(.subheadline).foregroundStyle(.secondary)
                }
                Picker("Account", selection: Binding(get: { selected ?? "" }, set: { chosen = $0; requestID = UUID() })) {
                    ForEach(choices) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .accessibilityIdentifier("continue-account-picker")
                Text("The conversation so far will be sent to the organisation behind the chosen account. "
                     + "The session restarts on that account with its conversation; the agent must be idle.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if working {
                    ProgressView("Continuing…")
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } secondary: {
            Button("Cancel") { dismiss() }.disabled(working)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
        } primary: {
            Button("Continue", action: start)
                .disabled(working || selected == nil)
                #if os(macOS)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                #endif
                .accessibilityIdentifier("continue-account-button")
        }
        #if os(macOS)
        .frame(width: 460, height: 330)
        #endif
        .interactiveDismissDisabled(working)
    }

    private func start() {
        guard !working, let account = selected else { return }
        working = true
        issue = nil
        Task {
            defer { working = false }
            do {
                let change = try await TerminalHTTP.continueOnAccount(session, on: host, account: account,
                                                                     requestID: requestID)
                continued(change.session)
                dismiss()
            } catch {
                issue = error.localizedDescription
                // A reply from the host settles this attempt. A lost connection keeps the ID, so a retry is safe.
                if case TerminalHostError.detail = error { requestID = UUID() }
                else if case TerminalHostError.http = error { requestID = UUID() }
            }
        }
    }
}

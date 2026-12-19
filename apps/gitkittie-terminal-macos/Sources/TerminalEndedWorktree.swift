import SwiftUI

/// A worktree whose session has ended, picked for removal from the recovery menus.
struct EndedWorktreeRemoval: Identifiable {
    let host: TerminalHost
    let session: RecoverableTerminalSession
    let worktree: RecoverableWorktree
    var id: String { session.id }
}

/// Removes the worktree of an ended session. Deliberate: the host refuses while anything runs in it or while it has
/// uncommitted changes, and the branch stays unless the person chooses to delete it.
struct RemoveEndedWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: EndedWorktreeRemoval
    let removed: () -> Void

    @State private var deleteBranch = false
    @State private var working = false
    @State private var issue: String?
    @State private var refusal: WorktreeRemovalRefusal?
    @State private var force = false
    @State private var confirmUnpushed = false

    var body: some View {
        TerminalSheet(title: "Remove Worktree") {
            Form {
                Section {
                    Text("This removes the worktree folder \(target.worktree.path) from the host. The session has ended, so nothing running is affected.")
                    if let branch = target.worktree.branch {
                        Toggle("Also delete the branch \(branch)", isOn: $deleteBranch)
                        if !deleteBranch {
                            Text("The branch and its commits stay in the repository, so nothing committed is lost.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let refusal {
                    Section {
                        Label(refusal.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        if refusal.refused == "uncommitted" {
                            Text("Removing now discards those changes for good.").font(.caption)
                            Button("Discard Changes and Remove", role: .destructive) { force = true; run() }
                        } else {
                            Text("Deleting the branch now leaves those commits reachable only through the reflog.").font(.caption)
                            Button("Delete Branch Anyway", role: .destructive) { confirmUnpushed = true; run() }
                        }
                    }
                }
                if let issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                if working { ProgressView("Removing…") }
            }
            .formStyle(.grouped)
            .disabled(working)
        } secondary: {
            Button("Cancel") { dismiss() }.disabled(working)
        } primary: {
            Button("Remove", role: .destructive) { force = false; confirmUnpushed = false; run() }
                .disabled(working)
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 300)
        #endif
    }

    private func run() {
        working = true
        issue = nil
        Task {
            defer { working = false }
            do {
                switch try await TerminalHTTP.removeWorktree(at: target.worktree.path, on: target.host, force: force,
                                                             deleteBranch: deleteBranch, confirmUnpushed: confirmUnpushed) {
                case .removed: removed(); dismiss()
                case .needsConfirmation(let found): refusal = found
                }
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

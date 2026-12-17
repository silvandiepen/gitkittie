import GitPontCore
import SwiftUI

/// The dark surfaces of the Changes view, the same colours as the terminal chrome on each platform.
private enum ChangesPalette {
    #if os(macOS)
    static let background = TerminalChrome.background
    static let chrome = TerminalChrome.chrome
    static let accent = TerminalChrome.accent
    #else
    static let background = MobileTerminalTheme.background
    static let chrome = MobileTerminalTheme.surface
    static let accent = MobileTerminalTheme.accent
    #endif
}

/// What a session pane needs to offer the Changes view.
struct SessionGit {
    /// The device may close sessions, which removing a worktree does.
    let canRemoveWorktree: Bool
    /// The worktree was removed and its session ended.
    let removed: () -> Void
}

/// The branch of a session in a git repository, for the sidebar row.
struct TerminalBranchLabel: View {
    let branch: String
    let worktree: Bool

    var body: some View {
        Label(branch, systemImage: worktree ? "arrow.triangle.branch" : "point.3.connected.trianglepath.dotted")
            .labelStyle(.titleAndIcon)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityHidden(true)
    }
}

/// The Changes view of a session: files with their counts and diffs, the branch's commits, and a bar to commit,
/// push and open a pull request.
struct TerminalChangesView: View {
    let host: TerminalHost
    let session: TerminalSession
    let git: SessionGit
    /// Set by the command palette's Remove Worktree: the removal sheet opens once the summary has loaded, then this clears.
    @Binding var removalRequest: Bool
    let close: () -> Void

    @StateObject private var model: TerminalChangesModel
    @ObservedObject private var accounts = TerminalGitAccounts.shared
    @State private var message = ""
    @State private var expanded: Set<String> = []
    @State private var showingAccount = false
    @State private var showingPullRequest = false
    @State private var showingRemoval = false

    init(host: TerminalHost, session: TerminalSession, git: SessionGit, removalRequest: Binding<Bool> = .constant(false),
         close: @escaping () -> Void) {
        self.host = host
        self.session = session
        self.git = git
        _removalRequest = removalRequest
        self.close = close
        _model = StateObject(wrappedValue: TerminalChangesModel(host: host, session: session))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                    if let issue = model.issue { banner(issue, systemImage: "exclamationmark.triangle.fill", tint: .orange) }
                    if let notice = model.notice { banner(notice, systemImage: "checkmark.circle.fill", tint: .green) }
                    if let request = model.pullRequest { pullRequestRow(request) }
                    if let summary = model.summary {
                        content(summary)
                    } else if model.loading {
                        ProgressView("Reading changes…").frame(maxWidth: .infinity).padding(40)
                    }
                }
                .padding(.bottom, 12)
            }
            Divider()
            commitBar
        }
        .background(ChangesPalette.background)
        .environment(\.colorScheme, .dark)
        .task { await model.reload() }
        .sheet(isPresented: $showingAccount) { TerminalGitAccountSheet(accounts: accounts) }
        .sheet(isPresented: $showingPullRequest) {
            if let summary = model.summary {
                TerminalPullRequestSheet(summary: summary, model: model) { showingPullRequest = false }
            }
        }
        .sheet(isPresented: $showingRemoval) {
            RemoveWorktreeSheet(host: host, session: session, summary: model.summary) {
                showingRemoval = false
                git.removed()
            }
        }
        .onChange(of: removalRequest && model.summary?.worktree == true && git.canRemoveWorktree, initial: true) { _, ready in
            if ready { showingRemoval = true; removalRequest = false }
        }
        .onDisappear { removalRequest = false }
        .onChange(of: model.needsAccount) { _, needed in
            if needed { showingAccount = true; model.needsAccount = false }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(ChangesPalette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.summary?.branch ?? session.branch ?? "No branch").font(.headline).lineLimit(1)
                if let summary = model.summary {
                    Text(subtitle(summary)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if model.loading || model.busy != nil { ProgressView().controlSize(.small) }
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.reload() } }
                .labelStyle(.iconOnly)
                .disabled(model.loading || model.busy != nil)
            Menu {
                Button("Git Accounts…", systemImage: "person.badge.key") { showingAccount = true }
                if model.summary?.worktree == true, git.canRemoveWorktree {
                    Divider()
                    Button("Remove Worktree…", systemImage: "trash", role: .destructive) { showingRemoval = true }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden)
                .fixedSize()
            Button("Done", action: close).keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(ChangesPalette.chrome)
    }

    private func subtitle(_ summary: GitSessionSummary) -> String {
        var parts = [summary.repo]
        if let base = summary.base { parts.append("from \(base)") }
        let files = Set(summary.files.map(\.path)).count
        parts.append(files == 1 ? "1 file" : "\(files) files")
        if summary.additions > 0 || summary.deletions > 0 { parts.append("+\(summary.additions) −\(summary.deletions)") }
        if summary.ahead > 0 { parts.append("\(summary.ahead) ahead") }
        if summary.behind > 0 { parts.append("\(summary.behind) behind") }
        return parts.joined(separator: " · ")
    }

    // MARK: Content

    @ViewBuilder private func content(_ summary: GitSessionSummary) -> some View {
        if summary.files.isEmpty {
            Text("No uncommitted changes.").foregroundStyle(.secondary).padding(14)
        }
        ForEach(["staged", "unstaged", "untracked"], id: \.self) { area in
            let files = summary.files.filter { $0.area == area }
            if !files.isEmpty {
                sectionTitle(files[0].areaLabel, count: files.count)
                ForEach(files) { file in fileRow(file) }
            }
        }
        if summary.files_truncated {
            Text("Only the first files are listed.").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14)
        }
        sectionTitle(summary.base.map { "Commits not on \($0)" } ?? "Commits", count: summary.commits.count)
        if summary.commits.isEmpty {
            Text(summary.base == nil ? "No base branch to compare with." : "Nothing committed on this branch yet.")
                .foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 6)
        }
        ForEach(summary.commits) { commit in
            HStack(spacing: 8) {
                Text(commit.short).font(.caption.monospaced()).foregroundStyle(.secondary)
                Text(commit.subject).lineLimit(1)
                Spacer(minLength: 8)
                Text(Date(timeIntervalSince1970: commit.date), style: .relative).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
        if summary.unpushed > 0 {
            Label(summary.unpushed == 1 ? "1 commit is not on any remote." : "\(summary.unpushed) commits are not on any remote.",
                  systemImage: "icloud.and.arrow.up")
                .font(.caption).foregroundStyle(.secondary).padding(14)
        }
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).font(.subheadline.weight(.semibold))
            Text("\(count)").font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
        .accessibilityAddTraits(.isHeader)
    }

    private func fileRow(_ file: GitFileChange) -> some View {
        let open = expanded.contains(file.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if open { expanded.remove(file.id) } else { expanded.insert(file.id); Task { await model.loadDiff(file) } }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)).frame(width: 10)
                    Text(file.path).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 8)
                    if file.binary {
                        Text("binary").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(file.additions.map { "+\($0)" } ?? "+?").font(.caption.monospacedDigit()).foregroundStyle(.green)
                        Text("−\(file.deletions ?? 0)").font(.caption.monospacedDigit()).foregroundStyle(.red)
                    }
                    Text(file.status).font(.caption2).foregroundStyle(.secondary).frame(minWidth: 52, alignment: .trailing)
                }
                .padding(.horizontal, 14).padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(file.path), \(file.status), \(file.areaLabel)")
            .accessibilityValue(file.binary ? "binary" : "\(file.additions ?? 0) added, \(file.deletions ?? 0) removed")
            .accessibilityHint(open ? "Hides the diff" : "Shows the diff")
            if open { diff(for: file) }
        }
    }

    @ViewBuilder private func diff(for file: GitFileChange) -> some View {
        if let issue = model.diffIssues[file.id] {
            Text(issue).foregroundStyle(.orange).padding(.horizontal, 32).padding(.vertical, 6)
        } else if let diff = model.diffs[file.id] {
            if diff.binary {
                Text("Binary file").foregroundStyle(.secondary).padding(.horizontal, 32).padding(.vertical, 6)
            } else if diff.hunks.isEmpty {
                Text("No textual changes (mode or empty file).").foregroundStyle(.secondary)
                    .padding(.horizontal, 32).padding(.vertical, 6)
            } else {
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
                            Text(hunk.header).font(.caption.monospaced()).foregroundStyle(ChangesPalette.accent)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(ChangesPalette.chrome)
                            ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in diffLine(line) }
                        }
                        if diff.truncated {
                            Text("The diff is longer than what is shown here.").font(.caption).foregroundStyle(.secondary).padding(8)
                        }
                    }
                    .frame(minWidth: 320, alignment: .leading)
                }
                .padding(.leading, 24)
            }
        } else {
            ProgressView().controlSize(.small).padding(.horizontal, 32).padding(.vertical, 6)
        }
    }

    private func diffLine(_ line: GitDiffLine) -> some View {
        let marker = line.kind == "add" ? "+" : line.kind == "del" ? "−" : " "
        let tint: Color = line.kind == "add" ? .green : line.kind == "del" ? .red : .clear
        return HStack(alignment: .top, spacing: 6) {
            Text(line.old.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(.tertiary)
            Text(line.new.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(.tertiary)
            Text(marker).foregroundStyle(line.kind == "context" ? Color.secondary : tint)
            Text(line.text.isEmpty ? " " : line.text).foregroundStyle(line.kind == "context" ? Color.primary : tint)
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.caption.monospaced())
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(line.kind == "add" ? "Added" : line.kind == "del" ? "Removed" : "Unchanged"): \(line.text)")
    }

    private func banner(_ text: String, systemImage: String, tint: Color) -> some View {
        Label(text, systemImage: systemImage)
            .foregroundStyle(tint)
            .font(.callout)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(tint.opacity(0.1))
    }

    private func pullRequestRow(_ request: GitPullRequest) -> some View {
        HStack {
            let status = TerminalPullRequestStatus(request)
            Label("\(request.number.map { "Pull request #\($0)" } ?? "Pull request") · \(status.stateLabel)", systemImage: status.symbol)
            Spacer()
            Link("Open", destination: request.webURL)
        }
        .padding(12)
        .background(ChangesPalette.accent.opacity(0.12))
    }

    // MARK: Commit bar

    private var canCommit: Bool { model.summary?.files.isEmpty == false && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var commitBar: some View {
        VStack(spacing: 8) {
            TextField("Commit message", text: $message, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .disabled(model.busy != nil)
                .accessibilityIdentifier("changes-commit-message")
            HStack {
                Button("Commit All") {
                    let text = message
                    Task { if await model.commit(text) { message = "" } }
                }
                .disabled(!canCommit || model.busy != nil)
                .accessibilityHint("Stages every change and commits. Git hooks run.")
                Button("Push", systemImage: "arrow.up") { Task { await model.push() } }
                    .disabled(!canPush || model.busy != nil)
                Button("Open PR", systemImage: "arrow.triangle.pull") { showingPullRequest = true }
                    .disabled(!canPush || model.busy != nil || model.summary?.branch == nil)
                Spacer()
                if let busy = model.busy { Text(busy).font(.caption).foregroundStyle(.secondary) }
            }
            if let remote = model.summary?.remote, remote.https_url == nil {
                Text("The remote \(remote.name) cannot be reached over https, so Terminal cannot push or open a pull request here.")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            } else if model.summary != nil, model.summary?.remote == nil {
                Text("This repository has no remote.").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(ChangesPalette.chrome)
    }

    private var canPush: Bool { model.summary?.remote?.https_url != nil && model.summary?.branch != nil }
}

// MARK: - Pull request

private struct TerminalPullRequestSheet: View {
    let summary: GitSessionSummary
    @ObservedObject var model: TerminalChangesModel
    let done: () -> Void

    @State private var title: String
    @State private var text: String
    @State private var draft = false
    @State private var base: String

    init(summary: GitSessionSummary, model: TerminalChangesModel, done: @escaping () -> Void) {
        self.summary = summary
        self.model = model
        self.done = done
        _title = State(initialValue: summary.draft.title)
        _text = State(initialValue: summary.draft.body)
        _base = State(initialValue: summary.base ?? "main")
    }

    var body: some View {
        TerminalSheet(title: "Open Pull Request") {
            Form {
                Section {
                    LabeledContent("From", value: summary.branch ?? "")
                    TextField("Into", text: $base)
                        .font(.body.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    TextField("Title", text: $title)
                    TextField("Description", text: $text, axis: .vertical).lineLimit(3...10)
                    Toggle("Draft", isOn: $draft)
                }
                Section {
                    if summary.upstream == nil || summary.unpushed > 0 || summary.ahead > 0 {
                        Label("The branch is pushed first.", systemImage: "arrow.up")
                    }
                    Text("The pull request is created through GitPont with your connected git account.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let issue = model.issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                    if let busy = model.busy { ProgressView(busy) }
                }
            }
            .formStyle(.grouped)
        } secondary: {
            Button("Cancel", action: done)
        } primary: {
            Button("Open Pull Request") {
                Task {
                    await model.openPullRequest(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                body: text, draft: draft,
                                                base: base.trimmingCharacters(in: .whitespacesAndNewlines))
                    if model.pullRequest != nil { done() }
                }
            }
            .disabled(model.busy != nil || title.trimmingCharacters(in: .whitespaces).isEmpty
                      || base.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}

// MARK: - Git accounts (GitPont)

struct TerminalGitAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var accounts: TerminalGitAccounts
    @State private var instance = TerminalGitAccounts.instances[0]
    @State private var token = ""
    @State private var working = false
    @State private var issue: String?

    var body: some View {
        TerminalSheet(title: "Git Accounts") {
            Form {
                Section("Connected") {
                    if accounts.connections.isEmpty {
                        Text("No account yet. Pushing and pull requests need one.").foregroundStyle(.secondary)
                    }
                    ForEach(accounts.connections) { connection in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(connection.instance.displayName)
                                Text(connection.displayName ?? connection.accountLogin).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Disconnect", role: .destructive) { Task { await accounts.disconnect(connection) } }
                        }
                    }
                }
                Section("Add an Account") {
                    Picker("Git host", selection: $instance) {
                        ForEach(TerminalGitAccounts.instances, id: \.id) { Text($0.displayName).tag($0) }
                    }
                    SecureField("Personal access token", text: $token)
                        .accessibilityIdentifier("git-account-token")
                    Text("Create a token on your git host with access to the repositories you push to and to their pull requests. It stays in this device's Keychain, handled by GitPont, and is handed to the host only for the command that pushes.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let issue { Text(issue).foregroundStyle(.orange) }
                    Button("Connect") {
                        working = true
                        issue = nil
                        Task {
                            defer { working = false }
                            do {
                                try await accounts.connect(instance, token: token)
                                token = ""
                            } catch {
                                issue = accounts.message(for: error)
                            }
                        }
                    }
                    .disabled(working || token.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .formStyle(.grouped)
        } secondary: {
        } primary: {
            Button("Done") { dismiss() }
        }
        .task { await accounts.refresh() }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}

// MARK: - Remove worktree

private struct RemoveWorktreeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let session: TerminalSession
    let summary: GitSessionSummary?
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
                    Text("This ends the session and removes the worktree folder \(summary?.worktree_info?.path ?? "") from the host.")
                    Toggle("Also delete the branch \(summary?.branch ?? "")", isOn: $deleteBranch)
                    if !deleteBranch {
                        Text("The branch and its commits stay in the repository, so nothing committed is lost.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let unpushed = summary?.unpushed, unpushed > 0 {
                        Label(unpushed == 1 ? "1 commit exists nowhere but on this host." : "\(unpushed) commits exist nowhere but on this host.",
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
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
        .frame(minWidth: 460, minHeight: 360)
        #endif
    }

    private func run() {
        working = true
        issue = nil
        Task {
            defer { working = false }
            do {
                switch try await TerminalHTTP.removeWorktree(of: session, on: host, force: force, deleteBranch: deleteBranch,
                                                             confirmUnpushed: confirmUnpushed) {
                case .removed: removed()
                case .needsConfirmation(let found): refusal = found
                }
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

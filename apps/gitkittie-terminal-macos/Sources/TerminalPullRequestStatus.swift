import GitPontCore
import SwiftUI

/// Where a session's branch stands as a pull request, in the words and colours the header chip shows.
struct TerminalPullRequestStatus: Equatable {
    let number: Int?
    let state: GitPullRequestState
    let isDraft: Bool
    let url: URL

    init(_ request: GitPullRequest) {
        number = request.number
        state = request.state ?? .open
        isDraft = request.isDraft
        url = request.webURL
    }

    var title: String { number.map { "PR #\($0)" } ?? "PR" }

    /// Open, Draft, Merged or Closed. A merged or closed request is never a draft any more.
    var stateLabel: String {
        switch state {
        case .merged: "Merged"
        case .closed: "Closed"
        case .open: isDraft ? "Draft" : "Open"
        }
    }

    var symbol: String {
        switch state {
        case .merged: "arrow.triangle.merge"
        case .closed: "xmark.circle"
        case .open: isDraft ? "pencil.circle" : "arrow.triangle.pull"
        }
    }

    var tint: Color {
        switch state {
        case .merged: .purple
        case .closed: .red
        case .open: isDraft ? .secondary : .green
        }
    }

    var summary: String { "\(title), \(stateLabel.lowercased())" }
}

/// Looks up the pull request of a branch through GitPont. Terminal never asks a git host itself.
enum TerminalPullRequestLookup {
    /// The newest pull request whose source branch is `branch`, in any state; nil when there is none.
    /// Throws when GitPont has no account for the remote or the host refuses.
    static func find(branch: String, remote: URL) async throws -> GitPullRequest? {
        let pont = await TerminalGitAccounts.shared.pont
        let reference = try await pont.resolve(try pont.parse(url: remote))
        let repository = GitRepositoryReference(instance: reference.instance, namespace: reference.namespace,
                                                name: reference.name)
        // Listed newest-updated first, so the branch's latest request is the first match.
        let list = try await pont.pullRequests(GitPullRequestListQuery(repository: repository, filter: .all, perPage: 100))
        return list.items.first { $0.sourceBranch == branch }
    }
}

/// The pull request chip of one session. It reads the branch and remote from the host's Changes summary and the
/// request itself from GitPont, on open and when the session's activity changes, never on a timer.
@MainActor
final class TerminalPullRequestModel: ObservableObject {
    /// How long an answer is reused before another lookup is allowed.
    static let freshness: TimeInterval = 60

    @Published private(set) var status: TerminalPullRequestStatus?
    /// Why the status could not be read, for the chip's help text. nil when it was read, or when GitPont has no
    /// account for the remote (then there is nothing to show).
    @Published private(set) var problem: String?

    private var refreshed: Date?
    private var refreshing = false

    func refresh(host: TerminalHost, session: TerminalSession, force: Bool = false) async {
        guard !refreshing else { return }
        if !force, let refreshed, Date().timeIntervalSince(refreshed) < Self.freshness { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let summary = try await TerminalHTTP.gitSummary(of: session, on: host)
            guard let branch = summary.branch, branch != summary.base,
                  let address = summary.remote?.https_url, let remote = URL(string: address),
                  TerminalGitAccounts.shared.hasAccount(forRemote: address) else {
                status = nil
                problem = nil
                refreshed = Date()
                return
            }
            status = try await TerminalPullRequestLookup.find(branch: branch, remote: remote).map(TerminalPullRequestStatus.init)
            problem = nil
            refreshed = Date()
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// "PR #12 · Open", a link to the pull request.
struct TerminalPullRequestChip: View {
    let status: TerminalPullRequestStatus

    var body: some View {
        Link(destination: status.url) {
            Label("\(status.title) · \(status.stateLabel)", systemImage: status.symbol)
                .labelStyle(.titleAndIcon)
                .font(.caption.weight(.medium))
                .foregroundStyle(status.tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(status.tint.opacity(0.14), in: Capsule())
        }
        .help("Open \(status.title) in the browser")
        .accessibilityLabel(status.summary)
        .accessibilityHint("Opens the pull request")
        .accessibilityIdentifier("terminal-pull-request-chip")
    }
}

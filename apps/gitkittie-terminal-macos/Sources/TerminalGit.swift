import Foundation
import GitPontBitbucket
import GitPontCore
import GitPontForge
import GitPontGitCLI
import GitPontGitHub
import GitPontGitLab
import GitPontKeychain

// MARK: - What the host reports

/// Where a new session's worktree would go, as the host plans it for a folder and a branch name.
struct WorktreePlan: Decodable, Equatable {
    let repo: Bool
    let repo_name: String?
    let base_branch: String?
    let base_label: String?
    let root: String?
    let path: String?
    let branch: String?
    let error: String?
}

struct GitFileChange: Decodable, Identifiable, Hashable {
    let path: String
    /// staged, unstaged or untracked.
    let area: String
    let status: String
    /// nil when the file was too large to count.
    let additions: Int?
    let deletions: Int?
    let binary: Bool

    var id: String { area + "\u{0}" + path }

    var areaLabel: String {
        switch area {
        case "staged": "Staged"
        case "unstaged": "Unstaged"
        default: "Untracked"
        }
    }
}

struct GitCommitSummary: Decodable, Identifiable, Hashable {
    let sha: String
    let short: String
    let subject: String
    let author: String
    let date: TimeInterval

    var id: String { sha }
}

struct GitRemoteInfo: Decodable, Hashable {
    let name: String
    let url: String
    /// The same repository over https, which GitPont's credentials need. nil for a local path.
    let https_url: String?
    let host: String?
}

struct GitPullRequestDraft: Decodable, Hashable {
    let title: String
    let body: String
}

struct GitWorktreeInfo: Decodable, Hashable {
    let repo_root: String
    let branch: String
    let base_branch: String?
    let path: String
}

struct GitSessionSummary: Decodable {
    let repo: String
    let root: String
    let branch: String?
    let head: String?
    let worktree: Bool
    let base: String?
    let files: [GitFileChange]
    let files_truncated: Bool
    let commits: [GitCommitSummary]
    let upstream: String?
    let ahead: Int
    let behind: Int
    let unpushed: Int
    let remote: GitRemoteInfo?
    let draft: GitPullRequestDraft
    let worktree_info: GitWorktreeInfo?

    var additions: Int { files.reduce(0) { $0 + ($1.additions ?? 0) } }
    var deletions: Int { files.reduce(0) { $0 + ($1.deletions ?? 0) } }
}

struct GitDiffLine: Decodable, Hashable {
    /// add, del or context.
    let kind: String
    let old: Int?
    let new: Int?
    let text: String
}

struct GitDiffHunk: Decodable, Hashable {
    let header: String
    let lines: [GitDiffLine]
}

struct GitFileDiff: Decodable {
    let path: String
    let area: String
    let binary: Bool
    let hunks: [GitDiffHunk]
    let truncated: Bool
}

/// The host refused to remove a worktree until the person confirms what would be lost.
struct WorktreeRemovalRefusal: Decodable {
    let refused: String
    let message: String
    let dirty: Int
    let unpushed: Int
}

struct WorktreeRemoval: Decodable {
    let removed: Bool
    let branch_kept: Bool
}

enum WorktreeRemovalOutcome {
    case removed(WorktreeRemoval)
    case needsConfirmation(WorktreeRemovalRefusal)
}

// MARK: - Requests

extension TerminalHTTP {
    private static func gitRequest(_ operation: String, on host: TerminalHost, session: TerminalSession? = nil,
                                   query: [URLQueryItem] = [], post body: Data? = nil) throws -> URLRequest {
        guard var parts = URLComponents(url: host.endpoint(operation), resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        var items = query
        if let session {
            items = [URLQueryItem(name: "socket", value: session.socket), URLQueryItem(name: "id", value: session.id),
                     URLQueryItem(name: "generation", value: session.generation)] + items
        }
        parts.queryItems = items.isEmpty ? nil : items
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Hooks and pushes take a while.
        request.timeoutInterval = 330
        return request
    }

    static func worktreePlan(on host: TerminalHost, project: String, path: String, branch: String) async throws -> WorktreePlan {
        var query = [URLQueryItem(name: "project", value: project), URLQueryItem(name: "path", value: path)]
        if !branch.isEmpty { query.append(URLQueryItem(name: "branch", value: branch)) }
        var request = try gitRequest("worktree-plan", on: host, query: query)
        request.timeoutInterval = 15
        return try await fetch(request, on: host, longestDetail: 2000)
    }

    static func gitSummary(of session: TerminalSession, on host: TerminalHost) async throws -> GitSessionSummary {
        try await fetch(try gitRequest("session-git", on: host, session: session), on: host, longestDetail: 2000)
    }

    static func gitDiff(of file: GitFileChange, in session: TerminalSession, on host: TerminalHost) async throws -> GitFileDiff {
        let query = [URLQueryItem(name: "file", value: file.path), URLQueryItem(name: "area", value: file.area)]
        return try await fetch(try gitRequest("session-git-diff", on: host, session: session, query: query),
                               on: host, longestDetail: 2000)
    }

    static func gitCommit(message: String, in session: TerminalSession, on host: TerminalHost) async throws {
        struct Reply: Decodable { let commit: String }
        let body = try JSONEncoder().encode(["message": message])
        let _: Reply = try await fetch(try gitRequest("session-git-commit", on: host, session: session, post: body),
                                       on: host, longestDetail: 2000)
    }

    /// Hands the host GitPont's credential context for one push. The host uses it for that command only.
    static func gitPush(context: GitCLICredentialContext, in session: TerminalSession, on host: TerminalHost) async throws {
        struct Body: Encodable {
            let arguments_prefix: [String]
            let environment: [String: String]
        }
        struct Reply: Decodable { let branch: String }
        let body = try JSONEncoder().encode(Body(arguments_prefix: context.argumentsPrefix, environment: context.environment))
        let _: Reply = try await fetch(try gitRequest("session-git-push", on: host, session: session, post: body),
                                       on: host, longestDetail: 2000)
    }

    static func removeWorktree(of session: TerminalSession, on host: TerminalHost, force: Bool, deleteBranch: Bool,
                               confirmUnpushed: Bool) async throws -> WorktreeRemovalOutcome {
        let body = try JSONEncoder().encode(WorktreeRemovalBody(force: force, delete_branch: deleteBranch,
                                                                confirm_unpushed: confirmUnpushed))
        return try await removal(try gitRequest("session-worktree-remove", on: host, session: session, post: body), on: host)
    }

    /// Removes the worktree of a session that has ended. The host refuses while a session still runs in it.
    static func removeWorktree(at path: String, on host: TerminalHost, force: Bool, deleteBranch: Bool,
                               confirmUnpushed: Bool) async throws -> WorktreeRemovalOutcome {
        struct Body: Encodable {
            let path: String
            let force: Bool
            let delete_branch: Bool
            let confirm_unpushed: Bool
        }
        let body = try JSONEncoder().encode(Body(path: path, force: force, delete_branch: deleteBranch,
                                                 confirm_unpushed: confirmUnpushed))
        return try await removal(try gitRequest("worktrees/remove", on: host, post: body), on: host)
    }

    private struct WorktreeRemovalBody: Encodable {
        let force: Bool
        let delete_branch: Bool
        let confirm_unpushed: Bool
    }

    private static func removal(_ request: URLRequest, on host: TerminalHost) async throws -> WorktreeRemovalOutcome {
        let (data, status) = try await send(request, on: host)
        if status == 200 { return .removed(try JSONDecoder().decode(WorktreeRemoval.self, from: data)) }
        if status == 409, let refusal = try? JSONDecoder().decode(WorktreeRemovalRefusal.self, from: data) {
            return .needsConfirmation(refusal)
        }
        if let text = String(data: data, encoding: .utf8), !text.isEmpty, text.count < 2000 {
            throw TerminalHostError.detail(text)
        }
        throw TerminalHostError.http(status)
    }

    /// Sets (or, with an empty string, resets) where the host puts worktrees. Returns the location now in effect.
    static func saveWorktreeRoot(_ path: String, on host: TerminalHost) async throws -> (root: String, custom: Bool) {
        struct Reply: Decodable {
            let worktree_root: String
            let worktree_root_custom: Bool
        }
        var request = try gitRequest("host-settings", on: host, post: try JSONEncoder().encode(["worktree_root": path]))
        request.timeoutInterval = 15
        let reply: Reply = try await fetch(request, on: host, longestDetail: 600)
        return (reply.worktree_root, reply.worktree_root_custom)
    }
}

// MARK: - GitPont on this device

/// The git host accounts of this device, held by GitPont. A personal access token is stored in the Keychain
/// through GitPont's own store; Terminal never talks to a git host itself. Pushing takes GitPont's credential
/// context for the remote, and a pull request is created through GitPont.
@MainActor
final class TerminalGitAccounts: ObservableObject {
    static let shared = TerminalGitAccounts()

    /// The hosts a token can be added for, as GitPont names them.
    static let instances: [GitProviderInstance] = [.github, .gitLabCloud, .codeberg]

    @Published private(set) var connections: [GitConnection] = []
    let pont: GitPont

    private init() {
        let http = URLSessionHTTPClient()
        let service = (Bundle.main.bundleIdentifier ?? "app.hakobs.gitkittie.terminal") + ".git-pont"
        pont = GitPont(
            providers: [
                GitHubProvider(httpClient: http),
                GitLabProvider(httpClient: http, instances: [.gitLabCloud]),
                ForgeProvider(httpClient: http, instances: [.codeberg]),
                BitbucketProvider(httpClient: http)
            ],
            connectionStore: DefaultsConnectionStore(key: service + ".connections"),
            credentialStore: KeychainCredentialStore(service: service),
            httpClient: http
        )
        Task { await refresh() }
    }

    func refresh() async {
        connections = ((try? await pont.connections()) ?? []).sorted { $0.createdAt < $1.createdAt }
    }

    func connect(_ instance: GitProviderInstance, token: String) async throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TerminalHostError.detail("Paste an access token.") }
        try await pont.addConnection(instance: instance, credential: GitCredential(accessToken: trimmed),
                                     authMethod: .personalAccessToken)
        await refresh()
    }

    func disconnect(_ connection: GitConnection) async {
        try? await pont.removeConnection(id: connection.id)
        await refresh()
    }

    /// Whether GitPont has an account for the host of a remote address.
    func hasAccount(forRemote address: String) -> Bool {
        guard let host = URL(string: address)?.host?.lowercased() else { return false }
        return connections.contains { $0.instance.baseURL.host?.lowercased() == host }
    }

    func message(for error: Error) -> String {
        guard let error = error as? GitPontError else { return error.localizedDescription }
        switch error {
        case .authenticationRequired, .missingConnection:
            return "Connect a git account first."
        case .authenticationFailed(let detail):
            return "The git host refused the token. \(detail)"
        case .permissionDenied(let detail):
            return "The token is not allowed to do that. \(detail)"
        case .unsupportedCapability(let detail), .unsupportedURL(let detail), .providerUnavailable(let detail),
             .notFound(let detail), .invalidProviderResponse(let detail):
            return detail
        case .rateLimited:
            return "The git host is rate limiting requests. Try again in a minute."
        default:
            return "GitPont could not finish that."
        }
    }
}

/// GitPont's connection metadata (no secrets) kept in the app's defaults.
actor DefaultsConnectionStore: ConnectionStore {
    private let key: String

    init(key: String) { self.key = key }

    private func load() -> [GitConnection] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([GitConnection].self, from: data)) ?? []
    }

    private func store(_ connections: [GitConnection]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(connections), forKey: key)
    }

    func save(_ connection: GitConnection) async throws {
        var all = load().filter { $0.id != connection.id }
        all.append(connection)
        try store(all)
    }

    func connections() async throws -> [GitConnection] { load() }

    func connection(id: String) async throws -> GitConnection? { load().first { $0.id == id } }

    func delete(id: String) async throws { try store(load().filter { $0.id != id }) }
}

// MARK: - The Changes view's model

@MainActor
final class TerminalChangesModel: ObservableObject {
    let host: TerminalHost
    let session: TerminalSession

    @Published private(set) var summary: GitSessionSummary?
    @Published private(set) var loading = false
    @Published private(set) var busy: String?
    @Published var issue: String?
    @Published var notice: String?
    @Published private(set) var diffs: [String: GitFileDiff] = [:]
    @Published private(set) var diffIssues: [String: String] = [:]
    @Published private(set) var pullRequest: GitPullRequest?
    /// Set when GitPont has no account for the remote: the view offers to connect one.
    @Published var needsAccount = false

    init(host: TerminalHost, session: TerminalSession) {
        self.host = host
        self.session = session
    }

    func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let fresh = try await TerminalHTTP.gitSummary(of: session, on: host)
            summary = fresh
            diffs = diffs.filter { key, _ in fresh.files.contains { $0.id == key } }
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    func loadDiff(_ file: GitFileChange) async {
        guard diffs[file.id] == nil else { return }
        do {
            diffs[file.id] = try await TerminalHTTP.gitDiff(of: file, in: session, on: host)
            diffIssues[file.id] = nil
        } catch {
            diffIssues[file.id] = error.localizedDescription
        }
    }

    func commit(_ message: String) async -> Bool {
        guard busy == nil else { return false }
        busy = "Committing…"
        issue = nil
        notice = nil
        defer { busy = nil }
        do {
            try await TerminalHTTP.gitCommit(message: message, in: session, on: host)
            diffs = [:]
            notice = "Committed."
            await reload()
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    /// Pushes the branch with the credentials GitPont holds for the remote's host.
    @discardableResult
    func push() async -> Bool {
        guard busy == nil else { return false }
        guard let remote = summary?.remote, let address = remote.https_url, let url = URL(string: address) else {
            issue = "This repository has no remote that can be pushed to over https."
            return false
        }
        busy = "Pushing…"
        issue = nil
        notice = nil
        defer { busy = nil }
        do {
            let context = try await TerminalGitAccounts.shared.pont.gitCredentialContext(forRemoteURL: url)
            try await TerminalHTTP.gitPush(context: context, in: session, on: host)
            notice = "Pushed \(summary?.branch ?? "the branch")."
            await reload()
            return true
        } catch let error as GitPontError {
            if case .authenticationRequired = error { needsAccount = true }
            if case .missingConnection = error { needsAccount = true }
            issue = TerminalGitAccounts.shared.message(for: error)
            return false
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    /// Opens a pull request for the branch through GitPont, or finds the one that is already open. The branch is
    /// pushed first when the host has commits the remote lacks.
    func openPullRequest(title: String, body: String, draft: Bool, base: String) async {
        guard busy == nil, let current = summary, let branch = current.branch,
              let address = current.remote?.https_url, let url = URL(string: address) else {
            issue = "This repository has no remote that can be pushed to over https."
            return
        }
        if current.upstream == nil || current.unpushed > 0 || current.ahead > 0 {
            guard await push() else { return }
        }
        busy = "Opening pull request…"
        issue = nil
        defer { busy = nil }
        do {
            let pont = TerminalGitAccounts.shared.pont
            let reference = try await pont.resolve(try pont.parse(url: url))
            let repository = GitRepositoryReference(instance: reference.instance, namespace: reference.namespace,
                                                    name: reference.name)
            let query = GitPullRequestQuery(repository: repository, sourceBranch: branch, targetBranch: base)
            if let existing = try await pont.findPullRequest(query) {
                pullRequest = existing
                notice = "A pull request is already open for this branch."
                return
            }
            pullRequest = try await pont.createPullRequest(GitPullRequestRequest(
                repository: repository, title: title, body: body.isEmpty ? nil : body, sourceBranch: branch,
                targetBranch: base, draft: draft))
            notice = "Pull request opened."
        } catch {
            if let error = error as? GitPontError {
                if case .authenticationRequired = error { needsAccount = true }
                if case .missingConnection = error { needsAccount = true }
            }
            issue = TerminalGitAccounts.shared.message(for: error)
        }
    }
}

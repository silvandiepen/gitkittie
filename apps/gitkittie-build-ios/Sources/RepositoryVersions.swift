import Foundation
import GitKittieKit
import GitPontCore
import GitPontGitHub
import SwiftUI
import UIKit

@MainActor @Observable
final class RepositoryVersions {
    private static let auth = GitHubOAuthService(clientID: "Ov23li24tWFt7qLuLqCe", userAgent: "GitKittie Build")
    private let keychain = KeychainService(service: "app.hakobs.gitkittie.build")
    private let repositories = GitHubReposService(userAgent: "GitKittie Build")
    private let provider: GitHubProvider = {
        let configuration = URLSessionConfiguration.ephemeral
        // A checkpoint write and its revision read-back must observe the current branch head.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return GitHubProvider(httpClient: URLSessionHTTPClient(configuration: configuration))
    }()
    private var operation: Task<Void, Never>?
    private struct BackupRequest {
        let checkpoint: BuildCheckpoint
        let repositoryID: String?
        let branch: String
        let destination: ProjectBoardDestination?
    }
    private var pendingBackups: [UUID: BackupRequest] = [:]
    private(set) var code: GitHubDeviceAuthorization?
    private(set) var login: String?
    private(set) var hasSavedCredential = false
    private(set) var repos: [GitHubRepo] = []
    private(set) var commits: [GitCommitSummary] = []
    private(set) var branches: [GitPontCore.GitBranch] = []
    private(set) var selectedBranch = ""
    private(set) var busy = false
    private(set) var error: String?
    private(set) var backupStatus: String?
    private(set) var backingUp = false
    var selection = ""

    static func describe(_ error: Error) -> String {
        guard let gitError = error as? GitPontError else { return error.localizedDescription }
        switch gitError {
        case .authenticationRequired: return "Connect your Git account first."
        case .authenticationFailed(let message), .permissionDenied(let message), .notFound(let message),
             .providerUnavailable(let message), .unsupportedCapability(let message), .invalidProviderResponse(let message):
            return message
        case .conflict: return "The remote file changed. Review the current Git revision before retrying."
        case .rateLimited: return "The Git provider rate limit was reached. Try again later."
        case .fileTooLarge(_, let limit): return "A file exceeds the provider's \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)) limit."
        default: return gitError.localizedDescription
        }
    }

    static func checkDeviceSignIn() async throws -> String {
        let authorization = try await auth.requestDeviceAuthorization()
        guard !authorization.userCode.isEmpty, authorization.verificationURI.scheme == "https" else {
            throw GitHubOAuthError.invalidResponse
        }
        return "GitHub developer authorization returned a device code."
    }

    func verifyConnectedAccount() async throws -> Int? {
        guard let token = try keychain.load() else { return nil }
        _ = try await Self.auth.loadViewerLogin(token: token)
        return try await repositories.listRepositories(token: token).count
    }

    func connect() {
        guard !busy else { return }
        busy = true
        error = nil
        operation = Task {
            defer { code = nil; busy = false }
            do {
                let authorization = try await Self.auth.requestDeviceAuthorization()
                try Task.checkCancellation()
                code = authorization
                let token = try await Self.auth.waitForAccessToken(authorization: authorization)
                let viewer = try await Self.auth.loadViewerLogin(token: token)
                try Task.checkCancellation()
                try keychain.save(token)
                hasSavedCredential = true
                login = viewer
                code = nil
                try await loadRepositories(token: token)
            } catch is CancellationError {
                return
            } catch {
                self.error = Self.describe(error)
            }
        }
    }

    func cancel() { operation?.cancel() }

    func restore() async {
        guard login == nil, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let credential = try keychain.load()
            hasSavedCredential = credential != nil
            guard let token = credential else { return }
            login = try await Self.auth.loadViewerLogin(token: token)
            try await loadRepositories(token: token)
        } catch { self.error = Self.describe(error) }
    }

    func disconnect() {
        guard !busy else { return }
        do {
            try keychain.delete()
            hasSavedCredential = false
            login = nil
            selection = ""
            repos = []
            commits = []
            branches = []
            selectedBranch = ""
            error = nil
            UserDefaults.standard.removeObject(forKey: "build.gitRepository")
        } catch { self.error = Self.describe(error) }
    }

    func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            guard let token = try keychain.load() else { return }
            try await loadRepositories(token: token)
        } catch { self.error = Self.describe(error) }
    }

    func select(_ id: String) async {
        commits = []
        branches = []
        selectedBranch = ""
        UserDefaults.standard.set(id, forKey: "build.gitRepository")
        do {
            guard let token = try keychain.load() else { return }
            try await loadVersions(id, token: token)
        } catch { self.error = Self.describe(error) }
    }

    func selectBranch(_ name: String) async {
        guard !busy, branches.contains(where: { $0.name == name }) else { return }
        busy = true
        defer { busy = false }
        selectedBranch = name
        commits = []
        do {
            let (_, reference, context) = try destination(selection)
            let page = try await provider.commits(GitCommitHistoryQuery(repository: reference, ref: name), context: context)
            if selectedBranch == name { commits = page.items }
        } catch { self.error = Self.describe(error) }
    }

    func fetchBuildCheckpoint(repository id: String, revision: String) async throws -> BuildCheckpoint {
        guard !busy, !backingUp, !revision.isEmpty else { throw GitPontError.invalidProviderResponse("Wait for the current repository operation to finish.") }
        busy = true
        defer { busy = false }
        let (_, reference, context) = try destination(id)
        guard let data = try await remoteFile("GitKittieBuild/Checkpoint.json", reference, branch: revision, context: context) else {
            throw GitPontError.invalidProviderResponse("This revision does not contain a GitKittie Build checkpoint.")
        }
        let checkpoint = try JSONDecoder().decode(BuildCheckpoint.self, from: data)
        guard checkpoint.starterKit != nil, checkpoint.starterFiles?.isEmpty == false else {
            throw GitPontError.invalidProviderResponse("This checkpoint does not contain a supported SwiftUI project.")
        }
        return checkpoint
    }

    func verifyCheckpointFiles(_ checkpoint: BuildCheckpoint, repository id: String, revision: String) async throws {
        let (_, reference, context) = try destination(id)
        let expected = try appFiles(checkpoint)
        let source = checkpoint.starterKit.map { $0.sources + "/" + $0.entryPoint }.flatMap { expected[$0] == nil ? nil : $0 }
        let document = expected.keys.sorted().first(where: { $0.hasPrefix("GitKittieBuild/Docs/") })
        let ticket = expected.keys.sorted().first(where: { $0.hasPrefix(ProjectBoardFiles.defaultRoot + "/") && $0.contains("APP-") })
        guard let source, let document, let ticket else { throw CocoaError(.fileReadCorruptFile) }
        for path in [source, document, ticket] {
            guard try await remoteFile(path, reference, branch: revision, context: context) == expected[path] else {
                throw GitPontError.invalidProviderResponse("The saved revision differs at \(path).")
            }
        }
    }

    func createPrivateRepository(name: String) async -> String? {
        guard !busy, login != nil else { return nil }
        busy = true
        error = nil
        defer { busy = false }
        do {
            guard let token = try keychain.load(), let login else { throw GitPontError.authenticationRequired }
            let created = try await provider.createRepository(
                GitCreateRepositoryRequest(name: name, isPrivate: true, initializeWithReadme: true),
                context: requestContext(login: login, token: token)
            )
            let id = "\(created.reference.namespace)/\(created.reference.name)"
            UserDefaults.standard.set(id, forKey: "build.gitRepository")
            selection = id
            do { try await loadRepositories(token: token) }
            catch { self.error = "Repository created. Refresh failed. \(Self.describe(error))" }
            return id
        } catch {
            self.error = Self.describe(error)
            return nil
        }
    }

    func useProjectRepository(_ id: String?) {
        selection = id ?? ""
        if !backingUp { backupStatus = nil }
        commits = []
        branches = []
        selectedBranch = ""
        UserDefaults.standard.set(id, forKey: "build.gitRepository")
    }

    func backup(_ checkpoint: BuildCheckpoint, repositoryID: String?, branch: String,
                boardDestination: ProjectBoardDestination?) async {
        guard repositoryID != nil || boardDestination != nil else { return }
        pendingBackups[checkpoint.projectID] = BackupRequest(checkpoint: checkpoint, repositoryID: repositoryID,
                                                             branch: branch, destination: boardDestination)
        guard !backingUp else { return }
        backingUp = true
        defer { backingUp = false }
        while let id = pendingBackups.keys.first, let request = pendingBackups.removeValue(forKey: id) {
            await sendBackup(request)
        }
    }

    private func sendBackup(_ request: BackupRequest) async {
        let checkpoint = request.checkpoint
        let branch = request.branch
        let boardDestination = request.destination
        let repositoryID = request.repositoryID
        backupStatus = "Backing up this checkpoint…"
        var results: [String] = []
        if let repositoryID {
            do {
                let snapshot = boardDestination == nil ? checkpoint : checkpoint.excludingBoard()
                let (repo, reference, context) = try destination(repositoryID)
                let path = "GitKittieBuild/Checkpoint.json"
                let stored = try await remoteFile(path, reference, branch: branch, context: context)
                let previous = try stored.map { try JSONDecoder().decode(BuildCheckpoint.self, from: $0) }
                if previous?.id != snapshot.id || (previous?.board == nil) != (snapshot.board == nil) {
                    if stored == nil {
                        do {
                            _ = try await provider.commits(
                                GitCommitHistoryQuery(repository: reference, ref: branch, perPage: 1), context: context
                            )
                        } catch GitPontError.notFound {
                            _ = try await provider.createBranch(
                                GitCreateBranchRequest(repository: reference, name: branch, fromRef: repo.defaultBranch),
                                context: context
                            )
                        }
                    }
                    var current = try appFiles(snapshot)
                    current[path] = try JSONEncoder().encode(snapshot)
                    var baseline = try previous.map(appFiles) ?? [:]
                    if previous?.board == nil && snapshot.board != nil {
                        for docsPath in ProjectBoardFiles.docs(snapshot).keys {
                            if try await remoteFile(docsPath, reference, branch: branch, context: context) == nil {
                                baseline[docsPath] = nil
                            }
                        }
                    }
                    baseline[path] = stored
                    try await commit(current, previous: baseline, reference: reference, branch: branch, context: context)
                }
                results.append("App checkpoint backed up.")
            } catch {
                results.append("App backup failed. \(Self.describe(error))")
            }
        }
        if let boardDestination, let board = checkpoint.board {
            do {
                let (repo, reference, context) = try destination(boardDestination.repository)
                let branch = repo.defaultBranch
                let root = boardDestination.root
                guard root.isEmpty || ProjectBoardFiles.validRoot(root) else { throw ProjectBoardFiles.ExportError.invalidBoard }
                let rootPrefix = root.isEmpty ? "" : root + "/"
                let readmePath = rootPrefix + "README.md"
                let readme = try await remoteFile(readmePath, reference, branch: branch, context: context)
                let config: BoardConfig?
                if let readme {
                    guard let yaml = BoardMarkdown.splitFrontmatter(String(decoding: readme, as: UTF8.self)).frontmatter,
                          yaml.range(of: #"(?m)^config:[ \t]*["']?board["']?[ \t]*$"#, options: .regularExpression) != nil else {
                        throw ProjectBoardFiles.ExportError.invalidBoard
                    }
                    config = try BoardStore.parseBoardConfig(yaml: yaml)
                } else {
                    config = nil
                }
                var current = try ProjectBoardFiles.board(board, projectID: checkpoint.projectID,
                                                          title: checkpoint.title, root: root, existing: config, shared: true)
                let initialReadme = current.removeValue(forKey: readmePath)
                let prefix = rootPrefix + ProjectBoardFiles.projectName(checkpoint.projectID) + "/"
                let path = prefix + ".gitkittie-build.json"
                let stored = try await remoteFile(path, reference, branch: branch, context: context)
                var previous = try stored.map { try JSONDecoder().decode([String: Data].self, from: $0) } ?? [:]
                guard previous.keys.allSatisfy({ $0.hasPrefix(prefix) && $0 != path && ProjectBoardFiles.validRoot($0.hasSuffix("/.gitkeep") ? String($0.dropLast(9)) : $0) }) else {
                    throw ProjectBoardFiles.ExportError.invalidBoard
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                current[path] = try encoder.encode(current)
                current[readmePath] = initialReadme
                previous[path] = stored
                try await commit(current, previous: previous, reference: reference, branch: branch, context: context)
                results.append("Tickets backed up to the shared board.")
            } catch {
                results.append("Shared board backup failed. \(Self.describe(error))")
            }
        }
        backupStatus = results.joined(separator: " ")
    }

    private func appFiles(_ checkpoint: BuildCheckpoint) throws -> [String: Data] {
        var current = ProjectBoardFiles.docs(checkpoint)
        if !checkpoint.source.isEmpty { current["GitKittieBuild/SampleApp.m"] = Data(checkpoint.source.utf8) }
        if let kit = checkpoint.starterKit, let starterFiles = checkpoint.starterFiles {
            for (path, data) in starterFiles {
                let components = path.split(separator: "/", omittingEmptySubsequences: false)
                let safe = components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }
                if safe && (BuildAgentLibrary.allCases.contains(where: { $0.path == path }) || path == kit.manifestPath || path == kit.privacyManifestPath ||
                            path == kit.root + "/" + ProjectIcon.relativePath || path == kit.root + "/" + ProjectIcon.catalogPath ||
                            (path.hasPrefix(kit.root + "/Feedback/") && path.hasSuffix(".jpg")) ||
                            (path.hasPrefix(kit.sources + "/") && path.hasSuffix(".swift"))) {
                    current[path] = data
                }
            }
        }
        if let board = checkpoint.board {
            current.merge(try ProjectBoardFiles.board(board, projectID: checkpoint.projectID, title: checkpoint.title),
                          uniquingKeysWith: { _, new in new })
        }
        return current
    }

    private func destination(_ id: String) throws -> (GitHubRepo, GitRepositoryReference, GitProviderRequestContext) {
        guard let repo = repos.first(where: { $0.id == id }), let login, let token = try keychain.load() else {
            throw GitPontError.authenticationRequired
        }
        return (repo, reference(for: repo), requestContext(login: login, token: token))
    }

    private func remoteFile(_ path: String, _ repository: GitRepositoryReference, branch: String,
                            context: GitProviderRequestContext) async throws -> Data? {
        do {
            return try await provider.readFile(GitFileReference(repository: repository, path: path, ref: branch),
                                               context: context).content
        } catch GitPontError.notFound {
            return nil
        }
    }

    private func commit(_ current: [String: Data], previous: [String: Data], reference: GitRepositoryReference,
                        branch: String, context: GitProviderRequestContext) async throws {
        var operations: [GitFileOperation] = []
        for path in Set(current.keys).union(previous.keys).sorted() where current[path] != previous[path] {
            let remote = try await remoteFile(path, reference, branch: branch, context: context)
            if remote == current[path] { continue }
            guard remote == previous[path] else {
                throw GitPontError.invalidProviderResponse("The repository changed \(path). The local version was kept for review.")
            }
            operations.append(GitFileOperation(path: path, content: current[path]))
        }
        guard !operations.isEmpty else { return }
        _ = try await provider.commitFiles(
            GitMultiFileCommit(repository: reference, branch: branch, message: "chore(build): save project checkpoint",
                               operations: operations), context: context
        )
    }

    private func reference(for repo: GitHubRepo) -> GitRepositoryReference {
        GitRepositoryReference(instance: .github, namespace: repo.ownerLogin, name: repo.name,
                               defaultBranch: repo.defaultBranch, cloneHTTPSURL: repo.cloneURL)
    }

    private func requestContext(login: String, token: String) -> GitProviderRequestContext {
        let now = Date()
        let connection = GitConnection(id: "build-github", instance: .github, accountID: login, accountLogin: login,
                                       authMethod: .oauthDevice, createdAt: now, updatedAt: now)
        return GitProviderRequestContext(connection: connection, credential: GitCredential(accessToken: token))
    }

    private func loadRepositories(token: String) async throws {
        error = nil
        let available = try await repositories.listRepositories(token: token)
        repos = available.sorted { $0.fullName.localizedStandardCompare($1.fullName) == .orderedAscending }
        let saved = UserDefaults.standard.string(forKey: "build.gitRepository")
        selection = repos.first { $0.id == saved }?.id ?? ""
        try await loadVersions(selection, token: token)
    }

    private func loadVersions(_ id: String, token: String) async throws {
        guard let repo = repos.first(where: { $0.id == id }), let login else { return }
        let reference = reference(for: repo)
        let context = requestContext(login: login, token: token)
        let branchPage = try await provider.branches(repository: reference, context: context)
        guard selection == id else { return }
        branches = branchPage.items
        if !branches.contains(where: { $0.name == selectedBranch }) { selectedBranch = repo.defaultBranch }
        let branch = selectedBranch
        let page = try await provider.commits(GitCommitHistoryQuery(repository: reference, ref: branch), context: context)
        if selection == id && selectedBranch == branch { commits = page.items }
    }
}

struct RepositoryVersionsSection: View {
    @Environment(\.scenePhase) private var scenePhase
    let model: RepositoryVersions
    var showsHistory = true
    var connectionOnly = false
    var onRepositoryChanged: (String?) -> Void = { _ in }
    var onImportRevision: ((String, String) async -> Bool)? = nil
    @State private var selectedRevision: GitCommitSummary?
    @State private var importFailed = false
    @State private var showsCreateRepository = false
    @State private var repositoryName = ""

    var body: some View {
        Section("GitHub") {
            if let login = model.login {
                LabeledContent("Account", value: login)
                if !connectionOnly {
                if !model.repos.isEmpty {
                    Picker("Repository", selection: repositorySelection) {
                        Text("Keep this project local").tag("")
                        ForEach(model.repos) { Text($0.fullName).tag($0.id) }
                    }
                    .disabled(model.busy)
                }
                Button("Create Private Repository", systemImage: "plus") {
                    repositoryName = ""
                    showsCreateRepository = true
                }
                .disabled(model.busy)
                if showsHistory {
                    if !model.branches.isEmpty {
                        Picker("Branch", selection: Binding(get: { model.selectedBranch }, set: { branch in
                            Task { await model.selectBranch(branch) }
                        })) {
                            ForEach(model.branches, id: \.name) { branch in Text(branch.name).tag(branch.name) }
                        }.disabled(model.busy || model.backingUp)
                    }
                    ForEach(model.commits) { commit in
                        if onImportRevision != nil {
                            Button { selectedRevision = commit } label: { revisionLabel(commit) }
                                .disabled(model.busy || model.backingUp)
                        } else { revisionLabel(commit) }
                    }
                    if importFailed { Text("Could not import this checkpoint. Check the project status for details.").font(.footnote).foregroundStyle(.secondary) }
                }
                }
                Button(connectionOnly ? "Refresh Repositories" : "Refresh Versions") { Task { await model.refresh() } }.disabled(model.busy)
                Button("Disconnect GitHub", role: .destructive) { model.disconnect() }.disabled(model.busy)
            } else if let code = model.code {
                Link("Open GitHub Sign-In", destination: code.verificationURI)
                HStack {
                    Text(code.userCode).monospaced()
                    Spacer()
                    Button("Copy Code") { UIPasteboard.general.string = code.userCode }
                        .buttonStyle(.bordered)
                }
                Button("Cancel", role: .cancel) { model.cancel() }
            } else if model.hasSavedCredential {
                Text("Your GitHub sign-in is saved on this iPhone. Connect to the internet to check the account and repositories.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Retry GitHub Connection", systemImage: "arrow.clockwise") { Task { await model.restore() } }
                    .disabled(model.busy)
                Button("Reconnect GitHub", systemImage: "person.crop.circle.badge.checkmark") { model.connect() }
                    .disabled(model.busy)
                Button("Disconnect GitHub", role: .destructive) { model.disconnect() }.disabled(model.busy)
            } else {
                Button("Connect GitHub", systemImage: "point.3.connected.trianglepath.dotted") { model.connect() }
                    .disabled(model.busy)
            }
            if model.busy { ProgressView() }
            if let error = model.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
        .alert("Create Private Repository", isPresented: $showsCreateRepository) {
            TextField("Repository name", text: $repositoryName)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                Task {
                    if let id = await model.createPrivateRepository(name: repositoryName) { onRepositoryChanged(id) }
                }
            }
                .disabled(repositoryName.range(of: #"^[A-Za-z0-9._-]{1,100}$"#, options: .regularExpression) == nil)
        } message: {
            Text("Creates a private repository in your GitHub account for this project.")
        }
        .confirmationDialog("Open this revision as a new project?", isPresented: Binding(get: { selectedRevision != nil }, set: { if !$0 { selectedRevision = nil } }), titleVisibility: .visible) {
            if let revision = selectedRevision, let onImportRevision {
                Button("Import \(revision.shortSHA)") {
                    let repository = model.selection
                    let sha = revision.sha
                    selectedRevision = nil
                    Task { importFailed = !(await onImportRevision(repository, sha)) }
                }
            }
            Button("Cancel", role: .cancel) { selectedRevision = nil }
        } message: { Text("Your existing projects and local edits stay intact. The imported project has its own identity and backups are off until enabled.") }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if model.login == nil { await model.restore() }
            else { await model.refresh() }
        }
    }
    private func revisionLabel(_ commit: GitCommitSummary) -> some View {
        VStack(alignment: .leading) {
            Text(commit.subject)
            Text(commit.shortSHA).monospaced().font(.caption).foregroundStyle(.secondary)
        }
    }

    private var repositorySelection: Binding<String> {
        Binding(get: { model.selection }, set: { selected in
            model.selection = selected
            onRepositoryChanged(selected.isEmpty ? nil : selected)
            Task { await model.select(selected) }
        })
    }

}

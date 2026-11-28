#if GITPONT_ISSUES
import Foundation
import GitPontCore

extension AppModel {
    public var canListIssues: Bool {
        activeRepo?.kind == .provider && connection?.provider.capabilities.contains(.issueList) == true
    }

    public func retryGitHubIssues() async {
        await loadGitHubIssues(nextPage: issueRetryNextPage)
    }

    /// Issue requests are explicit and use GitPont's conditional HTTP client.
    public func loadGitHubIssues(nextPage: Bool = false) async {
        guard canListIssues, let repo = activeRepo, let connection else { return }
        let repository = GitRepositoryReference(instance: connection.instance, namespace: repo.namespace, name: repo.name)
        let key = IssueListKey(repository: repository, login: connection.login, credential: connection.token)
        if issueListKey != key {
            issueListKey = key
            githubIssues = []
            githubIssuesError = nil
            issueNextPage = nil
            issueLastRefresh = nil
            isLoadingGitHubIssues = false
        }
        guard !isLoadingGitHubIssues, let page = nextPage ? issueNextPage : 1 else { return }
        if !nextPage, let last = issueLastRefresh, Date().timeIntervalSince(last) < 60 { return }

        let request = UUID()
        issueRequest = request
        isLoadingGitHubIssues = true
        githubIssuesError = nil
        defer {
            if issueRequest == request { isLoadingGitHubIssues = false }
        }
        do {
            let response = try await connection.provider.issues(
                GitIssueListQuery(repository: repository, page: page),
                context: connection.requestContext
            )
            guard issueRequest == request, activeRepo?.id == repo.id,
                  self.connection?.token == connection.token, !Task.isCancelled else { return }
            if !nextPage {
                issueLastRefresh = Date()
                githubIssues = response.items
            } else {
                let loadedIDs = Set(githubIssues.map(\.id))
                githubIssues.append(contentsOf: response.items.filter { !loadedIDs.contains($0.id) })
            }
            issueNextPage = response.nextPage
        } catch {
            guard issueRequest == request, activeRepo?.id == repo.id,
                  self.connection?.token == connection.token, !Task.isCancelled else { return }
            issueRetryNextPage = nextPage
            githubIssuesError = error.localizedDescription
        }
    }
}

struct IssueListKey: Equatable {
    var repository: GitRepositoryReference
    var login: String
    var credential: String
}
#endif

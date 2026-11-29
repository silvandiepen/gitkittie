import Foundation
import GitPontCore
import GitPontGitHub

/// A GitHub repository as returned by `GET /user/repos`, reduced to the fields the
/// "pick a repository" step needs. Snake-case JSON keys are mapped via `CodingKeys`
/// and a nested `owner` object.
public struct GitHubRepo: Decodable, Sendable, Identifiable, Hashable {
    public var name: String
    public var fullName: String
    public var ownerLogin: String
    public var cloneURL: URL
    public var defaultBranch: String
    public var isPrivate: Bool

    public var id: String { fullName }

    public init(
        name: String,
        fullName: String,
        ownerLogin: String,
        cloneURL: URL,
        defaultBranch: String,
        isPrivate: Bool
    ) {
        self.name = name
        self.fullName = fullName
        self.ownerLogin = ownerLogin
        self.cloneURL = cloneURL
        self.defaultBranch = defaultBranch
        self.isPrivate = isPrivate
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case fullName = "full_name"
        case owner
        case cloneURL = "clone_url"
        case defaultBranch = "default_branch"
        case isPrivate = "private"
    }

    private struct Owner: Decodable {
        var login: String
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        fullName = try container.decode(String.self, forKey: .fullName)
        ownerLogin = try container.decode(Owner.self, forKey: .owner).login
        cloneURL = try container.decode(URL.self, forKey: .cloneURL)
        defaultBranch = try container.decode(String.self, forKey: .defaultBranch)
        isPrivate = try container.decode(Bool.self, forKey: .isPrivate)
    }
}

/// Maps GitPont repositories to the existing macOS repository picker model.
public struct GitHubReposService: Sendable {
    private let provider: GitHubProvider

    public init(userAgent: String = "GitKanban") {
        self.init(httpClient: gitHubHTTPClient(userAgent: userAgent))
    }

    init(httpClient: any HTTPClient) {
        provider = GitHubProvider(httpClient: httpClient)
    }

    public func listRepositories(token: String) async throws -> [GitHubRepo] {
        let now = Date()
        let connection = GitConnection(
            id: "repository-picker", instance: .github, accountID: "", accountLogin: "",
            authMethod: .personalAccessToken, createdAt: now, updatedAt: now
        )
        let context = GitProviderRequestContext(connection: connection, credential: GitCredential(accessToken: token))
        let repositories = try await provider.repositories(context: context)
        return try repositories.items.map { repository in
            let reference = repository.reference
            guard let cloneURL = reference.cloneHTTPSURL, let defaultBranch = reference.defaultBranch else {
                throw GitHubReposError.invalidResponse
            }
            return GitHubRepo(
                name: reference.name, fullName: "\(reference.namespace)/\(reference.name)",
                ownerLogin: reference.namespace, cloneURL: cloneURL, defaultBranch: defaultBranch,
                isPrivate: repository.isPrivate
            )
        }
    }
}

public enum GitHubReposError: LocalizedError, Equatable, Sendable {
    case invalidResponse
    case requestFailed(status: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "GitHub returned an invalid repositories response."
        case let .requestFailed(status):
            return "GitHub returned an unexpected response (HTTP \(status))."
        }
    }
}

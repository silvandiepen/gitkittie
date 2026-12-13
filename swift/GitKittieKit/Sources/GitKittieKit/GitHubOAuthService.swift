import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GitPontCore
import GitPontGitHub

public struct GitHubDeviceAuthorization: Equatable, Sendable {
    public var deviceCode: String
    public var userCode: String
    public var verificationURI: URL
    public var expiresIn: Int
    public var interval: Int

    public init(deviceCode: String, userCode: String, verificationURI: URL, expiresIn: Int, interval: Int) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.expiresIn = expiresIn
        self.interval = interval
    }
}

/// Device-flow orchestration for the macOS callers. GitPont owns the provider requests.
public struct GitHubOAuthService: Sendable {
    private let config: OAuthAppConfig
    private let provider: GitHubProvider

    public init(clientID: String, scope: String = "repo", userAgent: String = "GitKittie") {
        self.init(clientID: clientID, scope: scope, httpClient: gitHubHTTPClient(userAgent: userAgent))
    }

    init(clientID: String, scope: String, httpClient: any HTTPClient) {
        config = OAuthAppConfig(clientID: clientID, scopes: scope.split(separator: " ").map(String.init))
        provider = GitHubProvider(httpClient: httpClient)
    }

    public func requestDeviceAuthorization() async throws -> GitHubDeviceAuthorization {
        let result = try await provider.startOAuth(GitOAuthStartRequest(
            instance: .github, method: .oauthDevice, appConfig: config
        ))
        guard case let .device(session) = result else { throw GitHubOAuthError.invalidResponse }
        return GitHubDeviceAuthorization(
            deviceCode: session.deviceCode,
            userCode: session.userCode,
            verificationURI: session.verificationURI,
            expiresIn: Int(session.expiresAt.timeIntervalSinceNow.rounded()),
            interval: Int(session.interval)
        )
    }

    public func waitForAccessToken(authorization: GitHubDeviceAuthorization) async throws -> String {
        let deadline = Date().addingTimeInterval(TimeInterval(authorization.expiresIn))
        var interval = max(authorization.interval, 5)
        while Date() < deadline {
            try await Task.sleep(for: .seconds(min(TimeInterval(interval), deadline.timeIntervalSinceNow)))
            guard Date() < deadline else { break }

            do {
                let credential = try await provider.completeOAuth(GitOAuthCompletionRequest(
                    instance: .github, method: .oauthDevice, appConfig: config,
                    deviceCode: authorization.deviceCode
                ))
                guard !credential.accessToken.isEmpty else { throw GitHubOAuthError.invalidResponse }
                return credential.accessToken
            } catch GitPontError.authenticationFailed(let message) {
                let description = message.lowercased()
                if description.contains("pending") { continue }
                if description.contains("slow") || description.contains("too quickly") {
                    interval += 5
                    continue
                }
                if description.contains("expired") { throw GitHubOAuthError.expired }
                if description.contains("denied") || description.contains("declined") {
                    throw GitHubOAuthError.denied
                }
                throw GitHubOAuthError.failed(message)
            }
        }
        throw GitHubOAuthError.expired
    }

    public func loadViewerLogin(token: String) async throws -> String {
        try await provider.account(instance: .github, credential: GitCredential(accessToken: token)).login
    }
}

func gitHubHTTPClient(userAgent: String) -> URLSessionHTTPClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
    return URLSessionHTTPClient(configuration: configuration)
}

public enum GitHubOAuthError: LocalizedError, Equatable, Sendable {
    case denied
    case expired
    case failed(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .denied:
            return "GitHub authorization was cancelled."
        case .expired:
            return "GitHub authorization expired. Try connecting again."
        case let .failed(message):
            return message
        case .invalidResponse:
            return "GitHub returned an invalid authorization response."
        }
    }
}

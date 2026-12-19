import Foundation

/// A failure from the shelf, in words the person can read.
struct ShelfError: LocalizedError, Equatable {
    let message: String
    let status: Int?

    var errorDescription: String? { message }
    var isUnauthorized: Bool { status == 401 }
}

/// The Shelf HTTP API (`/api/v1`). UI-agnostic; the AppModel owns one and replaces it on sign-in.
struct ShelfClient: Sendable {
    let baseURL: URL
    let token: String?
    var session: URLSession = .shared

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    // MARK: Sign-in (no token yet)

    /// Spend a login link for a device token. The link works once.
    static func signIn(link: LoginLink, platform: ViewerPlatform, session: URLSession = .shared) async throws -> SignInResponse {
        let client = ShelfClient(baseURL: link.origin, token: nil, session: session)
        return try await client.send("POST", "login/\(link.secret)/token", body: ["platform": platform.rawValue])
    }

    // MARK: Reading

    func me() async throws -> MeResponse { try await send("GET", "me") }
    func apps() async throws -> [ShelfAppEntry] { try await (send("GET", "apps") as AppsResponse).apps }

    func builds(app: String, channel: String) async throws -> [ShelfBuild] {
        let response: BuildsResponse = try await send("GET", "apps/\(app)/builds", query: [URLQueryItem(name: "channel", value: channel), URLQueryItem(name: "limit", value: "50")])
        return response.builds
    }

    // MARK: Managing

    func devices() async throws -> [ShelfDevice] { try await (send("GET", "devices") as DevicesResponse).devices }
    func tokens() async throws -> [ShelfToken] { try await (send("GET", "tokens") as TokensResponse).tokens }
    func settings() async throws -> SettingsResponse { try await send("GET", "settings") }

    func invite(name: String, lifetime: InviteLifetime, manage: Bool) async throws -> InviteResponse {
        try await send("POST", "login-links", body: LinkRequest(name: name, ttlSeconds: lifetime.rawValue, manage: manage))
    }

    func revoke(tokenID: String) async throws {
        let _: OkResponse = try await send("DELETE", "tokens/\(tokenID)")
    }

    func createPushToken(name: String) async throws -> NewPushToken {
        try await send("POST", "tokens", body: ["name": name])
    }

    /// `keep` nil clears the override.
    func setRetention(app: String, channel: String, keep: Int?) async throws -> [RetentionSetting] {
        let response: RetentionResponse = try await send("PUT", "settings/retention", body: RetentionRequest(app: app, channel: channel, keep: keep))
        return response.retention
    }

    /// This device signs itself out: the server revokes its token.
    func signOut() async throws {
        let _: OkResponse = try await send("DELETE", "me")
    }

    // MARK: Transport

    private struct LinkRequest: Encodable { let name: String; let ttlSeconds: Int; let manage: Bool }
    private struct RetentionRequest: Encodable {
        let app: String
        let channel: String
        let keep: Int?

        // The server reads `keep: null` as "use the default", so nil must be written, not omitted.
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Keys.self)
            try container.encode(app, forKey: .app)
            try container.encode(channel, forKey: .channel)
            try container.encode(keep, forKey: .keep)
        }
        enum Keys: String, CodingKey { case app, channel, keep }
    }
    private struct RetentionResponse: Decodable { let retention: [RetentionSetting] }
    private struct ErrorBody: Decodable { let error: String }

    private func send<Response: Decodable & Sendable>(_ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable & Sendable)? = nil) async throws -> Response {
        var components = URLComponents(url: baseURL.appending(path: "api/v1/\(path)"), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw ShelfError(message: "The server address is not valid.", status: nil) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            request.httpBody = try encoder.encode(body)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ShelfError(message: "Could not reach the shelf: \(error.localizedDescription)", status: nil)
        }
        guard let http = response as? HTTPURLResponse else { throw ShelfError(message: "The shelf sent an unexpected answer.", status: nil) }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? Self.decoder.decode(ErrorBody.self, from: data))?.error
            throw ShelfError(message: Self.explain(status: http.statusCode, message: message), status: http.statusCode)
        }
        do {
            return try Self.decoder.decode(Response.self, from: data)
        } catch {
            throw ShelfError(message: "The shelf's answer could not be read.", status: http.statusCode)
        }
    }

    private static func explain(status: Int, message: String?) -> String {
        switch status {
        case 401: "This device is not signed in any more. Sign in again."
        case 403: message.map { "Not allowed: \($0)." } ?? "This device may not do that."
        case 410: "This link is not valid any more. Links work once and expire."
        default: message ?? "The shelf answered with status \(status)."
        }
    }
}

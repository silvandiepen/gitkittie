import Foundation
import Security

// What a GitKittie app needs from GitKittie Shelf (shelf.hakobs.com) to offer its own updates: sign in once with a
// login link, ask for its newest build, and install it. The full Shelf app has the rest (devices, tokens, retention).
// No dependencies, so an app links it without the git engine.

/// A login link pasted into the app: `https://host/login/shelf_link_…`. Spending it is a POST, never a GET.
public struct ShelfLoginLink: Equatable, Sendable {
    public let origin: URL
    public let secret: String

    /// Accepts the full link with whitespace around it. A bare secret is refused: it does not say which server it is for.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "login", parts[1].hasPrefix("shelf_link_") else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = url.port
        guard let originURL = origin.url else { return nil }
        self.origin = originURL
        self.secret = parts[1]
    }
}

/// One build on the shelf, as `/api/v1/apps/:app/builds` lists it.
public struct ShelfBuild: Decodable, Sendable, Equatable {
    public let id: String
    public let app: String
    public let channel: String
    public let platform: String
    public let version: String
    public let build: String
    public let branch: String?
    public let createdAt: Int
    /// Signed links; they expire (an hour by default), so ask for the build again right before installing.
    public let downloadUrl: URL?
    public let installUrl: URL?

    public var date: Date { Date(timeIntervalSince1970: TimeInterval(createdAt)) }
}

public struct ShelfError: LocalizedError, Equatable, Sendable {
    public let message: String
    public let status: Int?
    public var errorDescription: String? { message }
    public var isUnauthorized: Bool { status == 401 }
}

/// The platform a build is for, and the one this app runs on.
public enum ShelfPlatform: String, Sendable {
    case ios, macos

    public static var current: ShelfPlatform {
        #if os(macOS)
        .macos
        #else
        .ios
        #endif
    }
}

public enum ShelfUpdates {
    /// Whether a shelf build number is newer than the running one. Build numbers are whole numbers (CFBundleVersion);
    /// anything else is never offered, so a malformed entry cannot pose as an update.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidate = Int(candidate), let current = Int(current) else { return false }
        return candidate > current
    }

    /// The newest build for `platform` among `builds`, by build number.
    public static func newest(_ builds: [ShelfBuild], for platform: ShelfPlatform) -> ShelfBuild? {
        builds.filter { $0.platform == platform.rawValue && Int($0.build) != nil }
            .max { Int($0.build)! < Int($1.build)! }
    }
}

/// The Shelf HTTP API, the part an app needs for its own updates.
public struct ShelfClient: Sendable {
    public let baseURL: URL
    public let token: String?
    public var session: URLSession = .shared

    public init(baseURL: URL, token: String?, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    struct SignInResponse: Decodable { let token: String; let name: String }
    struct BuildsResponse: Decodable { let builds: [ShelfBuild] }
    struct OkResponse: Decodable { let ok: Bool }
    struct ErrorBody: Decodable { let error: String }

    /// Spends a login link for a device token, which the caller stores. The link works once.
    public static func signIn(_ link: ShelfLoginLink, platform: ShelfPlatform = .current,
                              session: URLSession = .shared) async throws -> (token: String, name: String) {
        let client = ShelfClient(baseURL: link.origin, token: nil, session: session)
        let response: SignInResponse = try await client.send("POST", "login/\(link.secret)/token", body: ["platform": platform.rawValue])
        return (response.token, response.name)
    }

    public func builds(app: String, channel: String, limit: Int = 20) async throws -> [ShelfBuild] {
        let response: BuildsResponse = try await send("GET", "apps/\(app)/builds", query: [
            URLQueryItem(name: "channel", value: channel), URLQueryItem(name: "limit", value: String(limit))
        ])
        return response.builds
    }

    /// The server revokes this device's token.
    public func signOut() async throws {
        let _: OkResponse = try await send("DELETE", "me")
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    func send<Response: Decodable>(_ method: String, _ path: String, query: [URLQueryItem] = [],
                                   body: [String: String]? = nil) async throws -> Response {
        var components = URLComponents(url: baseURL.appendingPathComponent("api/v1/\(path)"), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw ShelfError(message: "The shelf address is not valid.", status: nil) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw ShelfError(message: "Could not reach the shelf: \(error.localizedDescription)", status: nil) }
        guard let http = response as? HTTPURLResponse else { throw ShelfError(message: "The shelf sent an unexpected answer.", status: nil) }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? Self.decoder.decode(ErrorBody.self, from: data))?.error
            throw ShelfError(message: Self.explain(http.statusCode, message), status: http.statusCode)
        }
        do { return try Self.decoder.decode(Response.self, from: data) }
        catch { throw ShelfError(message: "The shelf's answer could not be read.", status: http.statusCode) }
    }

    static func explain(_ status: Int, _ message: String?) -> String {
        switch status {
        case 401: "This device is not signed in to the shelf any more. Sign in again with a new login link."
        case 403: message.map { "Not allowed: \($0)." } ?? "This device may not do that."
        case 410: "This login link is not valid any more. Links work once and expire."
        default: message ?? "The shelf answered with status \(status)."
        }
    }
}

/// An app's shelf sign-in: the server and the device token, in the Keychain on this device only (never synchronised),
/// readable after the first unlock. Each app keeps its own (`service`), as each signs in as its own device. Never log it.
public struct ShelfTokenStore: Sendable {
    public struct KeychainError: LocalizedError {
        public let status: OSStatus
        public var errorDescription: String? { (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)" }
    }

    public struct Saved: Codable, Equatable, Sendable {
        public let server: URL
        public let token: String
        public let name: String

        public init(server: URL, token: String, name: String) {
            self.server = server
            self.token = token
            self.name = name
        }
    }

    let service: String
    private let account = "shelf-sign-in"

    public init(service: String) { self.service = service }

    private var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }

    public func read() throws -> Saved? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw KeychainError(status: status) }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    public func save(_ saved: Saved) throws {
        try delete()
        var item = identity
        item[kSecValueData as String] = try JSONEncoder().encode(saved)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

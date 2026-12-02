import Foundation
import GitKittieKit

// The HTTP client for the media Worker (`apps/gitkittie-media`):
//   POST   /v1/spaces                          client proof header  -> {space, key}
//   PUT    /v1/spaces/:space/objects/:sha256   Bearer key, raw body
//   GET    /v1/spaces/:space/objects/:sha256   Bearer key
//   HEAD   /v1/spaces/:space/objects/:sha256   Bearer key
//   DELETE /v1/spaces/:space/objects/:sha256   Bearer key
//   GET    /v1/spaces/:space/usage             Bearer key -> {objects, bytes}
//   GET    /v1/spaces/:space/objects?cursor=   Bearer key -> {objects:[{sha256,size,uploaded}], next: string|null}

/// What can go wrong talking to the media service. No case carries the space key.
public enum MediaStoreError: Error, Equatable, Sendable, LocalizedError {
    case invalidConfig(String)
    /// The repo has no `media.json` (so there is no store to read from).
    case notConfigured
    case unauthorized
    case notFound
    case tooLarge
    case quotaExceeded
    case rejected(status: Int)
    case server(status: Int)
    case transport(String)
    case invalidResponse
    /// Bytes fetched for a pointer do not match its hash or size.
    case hashMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let reason): return "The media settings are not valid: \(reason)"
        case .notConfigured: return "This repo does not use the media store."
        case .unauthorized: return "The media store did not accept this repo's key."
        case .notFound: return "The media store does not have that file."
        case .tooLarge: return "That file is too large for the media store."
        case .quotaExceeded: return "The media store is full or rate limited. Try again later."
        case .rejected(let status): return "The media store refused the request (\(status))."
        case .server(let status): return "The media store had a problem (\(status))."
        case .transport(let message): return "Could not reach the media store: \(message)"
        case .invalidResponse: return "The media store sent an answer this app does not understand."
        case .hashMismatch: return "A file from the media store does not match its fingerprint."
        }
    }
}

public struct MediaUsage: Equatable, Sendable, Decodable {
    public let objects: Int
    public let bytes: Int
}

public struct MediaObjectInfo: Equatable, Sendable, Decodable {
    public let sha256: String
    public let size: Int
    public let uploaded: String?
}

public struct MediaListPage: Equatable, Sendable {
    public let objects: [MediaObjectInfo]
    /// Pass back to `list(cursor:)` for the next page; nil on the last.
    public let cursor: String?
}

/// What `MediaStore` needs from the service. The real one is `MediaStoreClient`; tests use a fake.
public protocol MediaObjectClient: Sendable {
    func put(sha256: String, data: Data, mimeType: String) async throws
    func get(sha256: String) async throws -> Data
    func exists(sha256: String) async throws -> Bool
    func delete(sha256: String) async throws
    func usage() async throws -> MediaUsage
    func list(cursor: String?) async throws -> MediaListPage
}

/// Sends one request. `URLSessionMediaTransport` is the real one; tests inject their own.
public protocol MediaTransport: Sendable {
    func send(_ request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionMediaTransport: MediaTransport {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    public init() {}

    public func send(_ request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        do {
            if let body { (data, response) = try await Self.session.upload(for: request, from: body) }
            else { (data, response) = try await Self.session.data(for: request) }
        } catch {
            throw MediaStoreError.transport((error as? URLError)?.localizedDescription ?? "network error")
        }
        guard let http = response as? HTTPURLResponse else { throw MediaStoreError.invalidResponse }
        return (data, http)
    }
}

public struct MediaStoreClient: MediaObjectClient {
    public let config: MediaConfig
    private let transport: any MediaTransport

    public init(config: MediaConfig, transport: any MediaTransport = URLSessionMediaTransport()) {
        self.config = config
        self.transport = transport
    }

    /// Asks the service for a new space (the client proof says this is a GitKittie app).
    /// The returned config is what to commit as `.gitkanban/media.json`.
    public static func createSpace(
        serviceURL: String, clientID: String, transport: any MediaTransport = URLSessionMediaTransport(),
        now: Date = Date()
    ) async throws -> MediaConfig {
        guard let base = URL(string: serviceURL), base.host != nil else {
            throw MediaStoreError.invalidConfig("service address")
        }
        let body = Data("{}".utf8)
        var request = URLRequest(url: base.appendingPathComponent("v1/spaces"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(RelayClientProof.header(clientID: clientID, body: body, time: now),
                         forHTTPHeaderField: RelayClientProof.headerName)
        let (data, response) = try await transport.send(request, body: body)
        guard response.statusCode == 200 || response.statusCode == 201 else {
            throw MediaStoreClient.error(for: response.statusCode)
        }
        struct Created: Decodable { let space: String; let key: String }
        guard let created = try? JSONDecoder().decode(Created.self, from: data) else {
            throw MediaStoreError.invalidResponse
        }
        let config = MediaConfig(url: serviceURL, space: created.space, key: created.key)
        do { return try MediaConfig.parse(config.serialised()) }
        catch { throw MediaStoreError.invalidResponse }
    }

    static func error(for status: Int) -> MediaStoreError {
        switch status {
        case 401, 403: return .unauthorized
        case 404: return .notFound
        case 413: return .tooLarge
        case 429: return .quotaExceeded // "too many spaces today"
        case 422: return .hashMismatch // the Worker: "body does not match sha256"
        case 500...: return .server(status: status)
        default: return .rejected(status: status)
        }
    }

    func makeRequest(_ method: String, _ path: String, query: [URLQueryItem] = []) throws -> URLRequest {
        guard var components = URLComponents(string: config.url) else { throw MediaStoreError.invalidConfig("url") }
        components.path = "/v1/spaces/\(config.space)/" + path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw MediaStoreError.invalidConfig("url") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func objectPath(_ sha256: String) throws -> String {
        guard MediaHex.isLowerHex(sha256, length: 64) else { throw MediaStoreError.invalidResponse }
        return "objects/\(sha256)"
    }

    public func put(sha256: String, data: Data, mimeType: String) async throws {
        var request = try makeRequest("PUT", try objectPath(sha256))
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        let (_, response) = try await transport.send(request, body: data)
        guard (200...204).contains(response.statusCode) else { throw Self.error(for: response.statusCode) }
    }

    public func get(sha256: String) async throws -> Data {
        let (data, response) = try await transport.send(try makeRequest("GET", try objectPath(sha256)), body: nil)
        guard response.statusCode == 200 else { throw Self.error(for: response.statusCode) }
        return data
    }

    public func exists(sha256: String) async throws -> Bool {
        let (_, response) = try await transport.send(try makeRequest("HEAD", try objectPath(sha256)), body: nil)
        if response.statusCode == 200 { return true }
        if response.statusCode == 404 { return false }
        throw Self.error(for: response.statusCode)
    }

    /// Deleting something already gone is not an error.
    public func delete(sha256: String) async throws {
        let (_, response) = try await transport.send(try makeRequest("DELETE", try objectPath(sha256)), body: nil)
        guard (200...204).contains(response.statusCode) || response.statusCode == 404 else {
            throw Self.error(for: response.statusCode)
        }
    }

    public func usage() async throws -> MediaUsage {
        let (data, response) = try await transport.send(try makeRequest("GET", "usage"), body: nil)
        guard response.statusCode == 200 else { throw Self.error(for: response.statusCode) }
        guard let usage = try? JSONDecoder().decode(MediaUsage.self, from: data) else {
            throw MediaStoreError.invalidResponse
        }
        return usage
    }

    public func list(cursor: String? = nil) async throws -> MediaListPage {
        let query = cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? []
        let (data, response) = try await transport.send(try makeRequest("GET", "objects", query: query), body: nil)
        guard response.statusCode == 200 else { throw Self.error(for: response.statusCode) }
        struct Page: Decodable { let objects: [MediaObjectInfo]; let next: String? }
        guard let page = try? JSONDecoder().decode(Page.self, from: data) else { throw MediaStoreError.invalidResponse }
        return MediaListPage(objects: page.objects, cursor: page.next)
    }
}

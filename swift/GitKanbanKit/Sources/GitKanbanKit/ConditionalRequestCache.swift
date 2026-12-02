import CryptoKit
import Foundation
import GitPontCore

/// A persistent conditional-GET cache that sits directly above the network client.
///
/// A relaunch of the app reads the same hundreds of directory listings and READMEs it read
/// the last time. GitHub does not count a conditional request answered `304 Not Modified`
/// against the hourly limit (when it is authenticated), so this stores each successful GET
/// with its validator on disk, sends it back as `If-None-Match` / `If-Modified-Since`, and
/// turns a `304` into the stored response. Callers see an ordinary `200`.
///
/// Only authenticated GETs are cached. Every other method passes through untouched. A request
/// that already carries its own validator is also passed through: its caller handles the `304`.
/// Entries are keyed by URL, `Accept` header and a hash of the authorization value, so one
/// account never reads another's body; the token itself is never written.
public actor ConditionalRequestCache: HTTPClient {
    /// The cache the app's provider connections share.
    public static let shared = ConditionalRequestCache(inner: UncachedHTTPClient(), directory: defaultDirectory)

    public static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("ProviderConditionalCache", isDirectory: true)
    }

    private struct Stored: Codable {
        var statusCode: Int
        var headers: [String: String]
        var body: Data
        var etag: String?
        var lastModified: String?
    }

    private struct IndexEntry {
        var bytes: Int
        var lastUsed: Date
    }

    /// Response headers worth replaying. Rate-limit headers are taken from the live answer.
    private static let keptHeaders: Set<String> = [
        "etag", "last-modified", "content-type", "link", "x-next-page", "x-page", "x-per-page",
        "x-total", "x-total-pages", "x-prev-page"
    ]

    private let inner: any HTTPClient
    private let directory: URL
    private let maxBodyBytes: Int
    private let capacityBytes: Int
    private var index: [String: IndexEntry]?
    private var totalBytes = 0

    public init(inner: any HTTPClient, directory: URL, maxBodyBytes: Int = 1_048_576, capacityBytes: Int = 60 * 1_048_576) {
        self.inner = inner
        self.directory = directory
        self.maxBodyBytes = maxBodyBytes
        self.capacityBytes = capacityBytes
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.method.uppercased() == "GET",
              let authorization = Self.value("Authorization", in: request.headers), !authorization.isEmpty,
              Self.value("If-None-Match", in: request.headers) == nil,
              Self.value("If-Modified-Since", in: request.headers) == nil else {
            return try await inner.send(request)
        }
        let name = Self.name(authorization: authorization, url: request.url,
                             accept: Self.value("Accept", in: request.headers) ?? "")
        let previous = load(name)
        var outgoing = request
        if let previous {
            if let etag = previous.etag { outgoing.headers["If-None-Match"] = etag }
            else if let modified = previous.lastModified { outgoing.headers["If-Modified-Since"] = modified }
        }

        let response = try await inner.send(outgoing)
        switch response.statusCode {
        case 304:
            guard let previous else { return response }
            touch(name)
            return Self.replay(previous, rateLimit: response.headers)
        case 200:
            store(response, as: name)
        case 401, 404, 410:
            remove(name)
        default:
            // A rate limit, a server error or a dropped answer says nothing about the entry.
            break
        }
        return response
    }

    /// Forget everything, on disk too. Call it when the account signs out.
    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        index = [:]
        totalBytes = 0
    }

    // MARK: Storage

    private func store(_ response: HTTPResponse, as name: String) {
        let etag = response.header("ETag")
        let modified = response.header("Last-Modified")
        guard response.body.count <= maxBodyBytes, etag != nil || modified != nil else {
            remove(name)
            return
        }
        let kept = response.headers.filter { Self.keptHeaders.contains($0.key.lowercased()) }
        let stored = Stored(statusCode: 200, headers: kept, body: response.body, etag: etag, lastModified: etag == nil ? modified : nil)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        loadIndex()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file(name), options: .atomic)
        } catch {
            remove(name)
            return
        }
        totalBytes += data.count - (index?[name]?.bytes ?? 0)
        index?[name] = IndexEntry(bytes: data.count, lastUsed: Date())
        evict()
    }

    private func load(_ name: String) -> Stored? {
        loadIndex()
        guard index?[name] != nil else { return nil }
        guard let data = try? Data(contentsOf: file(name)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.etag != nil || stored.lastModified != nil else {
            remove(name)
            return nil
        }
        return stored
    }

    private func touch(_ name: String) {
        let now = Date()
        index?[name]?.lastUsed = now
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file(name).path)
    }

    private func remove(_ name: String) {
        loadIndex()
        if let entry = index?.removeValue(forKey: name) { totalBytes -= entry.bytes }
        try? FileManager.default.removeItem(at: file(name))
    }

    private func evict() {
        guard totalBytes > capacityBytes, let entries = index else { return }
        for (name, _) in entries.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }) where totalBytes > capacityBytes {
            remove(name)
        }
    }

    /// Reads only file sizes and dates; bodies are read when a request needs them.
    private func loadIndex() {
        guard index == nil else { return }
        var found: [String: IndexEntry] = [:]
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        for url in files where url.pathExtension == "json" {
            let values = try? url.resourceValues(forKeys: Set(keys))
            found[url.deletingPathExtension().lastPathComponent] = IndexEntry(
                bytes: values?.fileSize ?? 0, lastUsed: values?.contentModificationDate ?? .distantPast)
        }
        index = found
        totalBytes = found.values.reduce(0) { $0 + $1.bytes }
    }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name + ".json") }

    // MARK: Helpers

    private static func name(authorization: String, url: URL, accept: String) -> String {
        let account = SHA256.hash(data: Data(authorization.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = [account, url.absoluteString, accept].joined(separator: "\n")
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func value(_ name: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The stored response as a fresh `200`, with the quota headers of the live `304`, so
    /// the app's rate-limit tracking keeps seeing the provider's current numbers.
    private static func replay(_ stored: Stored, rateLimit live: [String: String]) -> HTTPResponse {
        var headers = stored.headers
        for (key, value) in live {
            let lower = key.lowercased()
            guard lower.hasPrefix("x-ratelimit") || lower.hasPrefix("ratelimit") || lower == "retry-after" || lower == "date" else { continue }
            for existing in headers.keys where existing.lowercased() == lower { headers[existing] = nil }
            headers[key] = value
        }
        return HTTPResponse(statusCode: 200, headers: headers, body: stored.body)
    }
}

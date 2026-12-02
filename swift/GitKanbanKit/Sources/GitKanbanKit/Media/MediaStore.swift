import CryptoKit
import Foundation

/// The seam between "a file the user attached" and "what the repo holds".
///
/// A repo without `.gitkanban/media.json` keeps pictures in git, compressed. A repo with it keeps
/// a small pointer file and the bytes live in the media service, content-addressed by SHA-256.
/// Nothing here touches the repo: `store` returns what to write, `resolve` turns what was read
/// back into the real bytes.
public actor MediaStore {
    /// The GitKittie media service (`apps/gitkittie-media`, deployed), offered when a repo turns
    /// the store on. Same account subdomain pattern as `AppModel.defaultRelayURL`.
    public static let defaultServiceURL = "https://gitkittie-media.vandipyan.workers.dev"

    /// Files that are not pictures and are smaller than this stay in the repo as they are.
    public static let inRepoLimit = 64 * 1024

    public typealias ConfigLoader = @Sendable () async throws -> Data?
    public typealias ClientFactory = @Sendable (MediaConfig) -> any MediaObjectClient

    private let loadConfig: ConfigLoader
    private let makeClient: ClientFactory
    private let cacheDirectory: URL
    private var loaded = false
    private var config: MediaConfig?
    private var client: (any MediaObjectClient)?
    private var fetching: [String: Task<Data, Error>] = [:]

    /// - Parameters:
    ///   - loadConfig: returns the bytes of the repo's `.gitkanban/media.json`, or nil when the
    ///     file does not exist. It should throw when the read itself failed (offline, no access):
    ///     returning nil there would send files into git as if the repo had no store.
    ///   - cacheDirectory: where fetched files are kept, one file per hash. Defaults to the app's
    ///     Caches folder.
    ///   - clientFactory: builds the service client for a config. Defaults to `MediaStoreClient`.
    public init(
        loadConfig: @escaping ConfigLoader,
        cacheDirectory: URL? = nil,
        clientFactory: @escaping ClientFactory = { MediaStoreClient(config: $0) }
    ) {
        self.loadConfig = loadConfig
        self.makeClient = clientFactory
        self.cacheDirectory = cacheDirectory
            ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory).appendingPathComponent("GitKittieMedia", isDirectory: true)
    }

    // MARK: Whether the repo uses the store

    /// The repo's media settings, read once and kept; nil when the repo has no `media.json`.
    /// Throws `MediaStoreError.invalidConfig` when the file exists but is not valid, so a broken
    /// file never makes files silently land in git.
    public func configuration() async throws -> MediaConfig? {
        if loaded { return config }
        let data = try await loadConfig()
        let parsed: MediaConfig?
        if let data {
            do { parsed = try MediaConfig.parse(data) }
            catch let error as MediaConfig.ParseError { throw MediaStoreError.invalidConfig(error.reason) }
        } else { parsed = nil }
        config = parsed
        client = parsed.map(makeClient)
        loaded = true
        return parsed
    }

    /// True when the repo has a valid `media.json`. False on any failure to find out.
    public var usesStore: Bool {
        get async { ((try? await configuration()) ?? nil) != nil }
    }

    /// Forget the cached settings (after `media.json` was added, changed or removed).
    public func reload() {
        loaded = false
        config = nil
        client = nil
    }

    /// The space's object count and bytes, for a settings screen.
    public func usage() async throws -> MediaUsage {
        try await requireClient().usage()
    }

    private func requireClient() async throws -> any MediaObjectClient {
        guard try await configuration() != nil, let client else { throw MediaStoreError.notConfigured }
        return client
    }

    // MARK: Writing

    /// What to write into the repo for a file the user attached.
    ///
    /// - A file that already is a pointer comes back unchanged.
    /// - Pictures are compressed first on every board (`MediaEncoder`, unless `keepOriginal`).
    /// - Without `media.json`: the encoded bytes come back, to be written into git.
    /// - With `media.json`: the encoded bytes are uploaded, and the pointer (hash, size and type of
    ///   the encoded file, and its possibly changed name) is returned only after the service has
    ///   them. A failed upload throws and nothing is returned to write. Files that are not
    ///   pictures and are under `inRepoLimit` bytes stay in the repo as they are.
    public func store(_ data: Data, name: String, keepOriginal: Bool = false) async throws -> (data: Data, name: String) {
        if MediaPointer.parse(data) != nil { return (data, name) }
        let encoded = MediaEncoder.encode(data, name: name, keepOriginal: keepOriginal)
        guard try await configuration() != nil else { return (encoded.data, encoded.name) }
        let type = MediaEncoder.pictureType(of: encoded.data)
        if type == nil, encoded.data.count < Self.inRepoLimit { return (encoded.data, encoded.name) }

        let client = try await requireClient()
        let hash = Self.sha256(encoded.data)
        let mime = MediaEncoder.mimeType(for: type, name: encoded.name)
        if try await !client.exists(sha256: hash) {
            try await client.put(sha256: hash, data: encoded.data, mimeType: mime)
        }
        let pointer = MediaPointer(sha256: hash, size: encoded.data.count, type: mime, name: encoded.name)
        try? write(encoded.data, hash: hash) // keep it: the next look at this file is a cache hit
        return (pointer.serialised(), encoded.name)
    }

    // MARK: Reading

    /// The real bytes for what a repo file holds: for a pointer, the stored file (fetched once,
    /// then from the disk cache; checked against the pointer's hash and size, a mismatch throws
    /// `hashMismatch`); for anything else, the input unchanged.
    public func resolve(_ data: Data) async throws -> Data {
        guard let pointer = MediaPointer.parse(data) else { return data }
        if let cached = cached(pointer) { return cached }
        if let running = fetching[pointer.sha256] { return try await running.value }
        let client = try await requireClient()
        let task = Task<Data, Error> {
            let bytes = try await client.get(sha256: pointer.sha256)
            guard bytes.count == pointer.size, Self.sha256(bytes) == pointer.sha256 else {
                throw MediaStoreError.hashMismatch
            }
            return bytes
        }
        fetching[pointer.sha256] = task
        defer { fetching[pointer.sha256] = nil }
        let bytes = try await task.value
        try? write(bytes, hash: pointer.sha256)
        return bytes
    }

    // MARK: Cache

    private func cached(_ pointer: MediaPointer) -> Data? {
        let url = cacheDirectory.appendingPathComponent(pointer.sha256)
        guard let bytes = try? Data(contentsOf: url) else { return nil }
        guard bytes.count == pointer.size, Self.sha256(bytes) == pointer.sha256 else {
            try? FileManager.default.removeItem(at: url) // damaged on disk: fetch again
            return nil
        }
        return bytes
    }

    private func write(_ data: Data, hash: String) throws {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: cacheDirectory.appendingPathComponent(hash), options: .atomic)
    }

    static func sha256(_ data: Data) -> String {
        MediaHex.string(SHA256.hash(data: data))
    }
}

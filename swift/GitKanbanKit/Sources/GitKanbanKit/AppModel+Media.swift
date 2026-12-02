import Foundation
import GitKittieKit

// Pictures kept outside the repository, in the GitKittie media service. See `Media/` and
// `MediaSource.swift`. A repo that has `.gitkanban/media.json` keeps a small pointer file where a
// picture would be; every other repo keeps the picture, compressed, in git.

/// The `MediaStore` of one repository, shared by every source built for it (the app makes a new
/// source for each call, the store's cache and settings should outlive them).
final class MediaStoreHandle: @unchecked Sendable {
    /// How long `media.json` is believed: another device may turn the store on in the meantime.
    static let settingsLifetime: TimeInterval = 300

    private let lock = NSLock()
    private var provider: GitPontFileSource
    private var loadedAt = Date()
    private(set) var store: MediaStore!

    init(provider: GitPontFileSource) {
        self.provider = provider
        store = MediaStore(loadConfig: { [unowned self] in try await self.currentProvider().readDataIfPresent(MediaConfig.path) })
    }

    private func currentProvider() -> GitPontFileSource { lock.withLock { provider } }

    func update(_ provider: GitPontFileSource) { lock.withLock { self.provider = provider } }

    /// The store, with its settings read again when they are older than `settingsLifetime`.
    func current() async -> MediaStore {
        let stale = lock.withLock { () -> Bool in
            guard Date().timeIntervalSince(loadedAt) > Self.settingsLifetime else { return false }
            loadedAt = Date()
            return true
        }
        if stale { await store.reload() }
        return store
    }

    /// After `media.json` was written here.
    func reload() async {
        lock.withLock { loadedAt = Date() }
        await store.reload()
    }
}

final class MediaStoreRegistry: @unchecked Sendable {
    static let shared = MediaStoreRegistry()
    private let lock = NSLock()
    private var handles: [String: MediaStoreHandle] = [:]

    func handle(for repoID: String, provider: GitPontFileSource) -> MediaStoreHandle {
        lock.withLock {
            if let existing = handles[repoID] { existing.update(provider); return existing }
            let made = MediaStoreHandle(provider: provider)
            handles[repoID] = made
            return made
        }
    }

    func existing(_ repoID: String) -> MediaStoreHandle? { lock.withLock { handles[repoID] } }
}

/// What the Picture Storage sheet shows.
public struct MediaStoreStatus: Equatable, Sendable {
    public var usesStore: Bool
    public var usage: MediaUsage?
    /// The service's host name, for display.
    public var service: String?
}

extension AppModel {
    /// The provider source wrapped so pictures go to the media service where the repo asks for it.
    func mediaSource(wrapping provider: GitPontFileSource, repoID: String) -> MediaSource {
        MediaSource(base: provider, handle: MediaStoreRegistry.shared.handle(for: repoID, provider: provider))
    }

    /// An attachment as it should be stored: pictures compressed (this runs off the main actor),
    /// the name changed when the compression changed the file's type.
    static func compressedAttachment(_ data: Data, name: String) async -> (data: Data, name: String) {
        await Task.detached(priority: .userInitiated) {
            let encoded = MediaEncoder.encode(data, name: name)
            return (encoded.data, encoded.name)
        }.value
    }

    /// Whether the picture store can be offered for a repo: provider repositories (a folder has no
    /// history to keep pictures out of).
    public func canUseMediaStore(_ repo: AddedRepo) -> Bool { !repo.kind.isFolder && connection != nil }

    /// Whether the repo keeps its pictures in the store, and how much is in it.
    public func mediaStoreStatus(for repo: AddedRepo) async throws -> MediaStoreStatus {
        guard canUseMediaStore(repo), remoteSource(for: repo) != nil,
              let handle = MediaStoreRegistry.shared.existing(repo.id) else {
            return MediaStoreStatus(usesStore: false, usage: nil, service: nil)
        }
        let store = await handle.current()
        guard let config = try await store.configuration() else {
            return MediaStoreStatus(usesStore: false, usage: nil, service: nil)
        }
        return MediaStoreStatus(usesStore: true, usage: try await store.usage(), service: URL(string: config.url)?.host)
    }

    /// Make a space in the media service and commit `.gitkanban/media.json` so that new pictures
    /// of this repository go there. Pictures already in the repository stay where they are.
    /// Returns whether the repo now uses the store; on failure `errorMessage` says why.
    @discardableResult
    public func enableMediaStore(for repo: AddedRepo) async -> Bool {
        guard canUseMediaStore(repo), let writer = remoteSource(for: repo),
              let handle = MediaStoreRegistry.shared.existing(repo.id) else {
            errorMessage = "Picture storage is for repositories on GitHub or GitLab."
            return false
        }
        isSaving = true; errorMessage = nil; defer { isSaving = false }
        do {
            if try await handle.store.configuration() != nil { return true }
            let config = try await MediaStoreClient.createSpace(
                serviceURL: MediaStore.defaultServiceURL, clientID: RelayClientProof.clientID(in: defaults))
            // Written straight to the repository, not queued: the key is only worth having once it
            // is committed, and a failure here must be seen now.
            try await writer.write(path: MediaConfig.path, text: String(decoding: config.serialised(), as: UTF8.self),
                                   message: "chore(tasks): store pictures in the media service")
            await handle.reload()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

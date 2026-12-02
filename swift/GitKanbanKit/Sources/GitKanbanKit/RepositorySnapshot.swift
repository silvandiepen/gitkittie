import CryptoKit
import Foundation
import GitPontCore

/// Every path of a repository at one commit, with the id of each file's content.
///
/// A board app reads hundreds of folders and READMEs of one repository per launch. Asked one
/// by one, each answer is a counted request, and on GitHub a folder's validator changes with
/// every push to the repository, so a busy repository never answers `304`. This holds the
/// whole tree instead, from one request, and answers every listing from memory.
struct RepositoryTree: Sendable {
    let head: String
    private let byPath: [String: GitDirectoryEntry]
    private let children: [String: [GitDirectoryEntry]]

    init(head: String, entries: [GitDirectoryEntry]) {
        self.head = head
        var byPath: [String: GitDirectoryEntry] = [:]
        var children: [String: [GitDirectoryEntry]] = [:]
        byPath.reserveCapacity(entries.count)
        for entry in entries {
            byPath[entry.path] = entry
            children[Self.parent(of: entry.path), default: []].append(entry)
        }
        self.byPath = byPath
        self.children = children
    }

    var entries: [GitDirectoryEntry] { children.values.flatMap { $0 } }

    func entry(at path: String) -> GitDirectoryEntry? { byPath[path] }

    /// The entries directly inside a folder (`""` is the root), or nil when there is no such folder.
    func entries(in directory: String) -> [GitDirectoryEntry]? {
        if directory.isEmpty { return children[""] ?? [] }
        guard byPath[directory]?.type == .directory else { return nil }
        return children[directory] ?? []
    }

    /// Every file at any depth under a folder.
    func files(under directory: String) -> [GitDirectoryEntry] {
        let prefix = directory.isEmpty ? "" : directory + "/"
        return byPath.values.filter { $0.type == .file && $0.path.hasPrefix(prefix) }
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
}

/// One repository branch read from a snapshot, shared by every board source of that
/// repository so a launch asks the provider for the head once, not once per board.
///
/// - The head commit is looked up (one request, answered `304` and not counted when it has not
///   moved); when it is the commit already loaded, nothing else is fetched.
/// - A new head loads the whole tree in one request, unless the same commit was stored last
///   time. A repository too large for one answer reads as unsupported, and callers go back to
///   asking folder by folder.
/// - A file is read by its blob id, from the persistent `BlobCache` when it is there, so the
///   provider is only asked for contents it has not seen.
actor RepositorySnapshot {
    /// How long a looked-up head counts as current.
    static let freshInterval: TimeInterval = 5

    private enum State {
        case empty
        case ready(RepositoryTree)
        /// The tree cannot be used at this commit (too large for one answer).
        case tooLarge(head: String)
    }

    private let provider: any GitProvider
    private let context: GitProviderRequestContext
    private let repository: GitRepositoryReference
    private let branch: String
    private let blobs: BlobCache
    private let directory: URL?
    private let now: @Sendable () -> TimeInterval

    private var state: State = .empty
    private var checkedAt: TimeInterval?
    private var unsupportedUntil: TimeInterval?
    private var generation = 0
    private var refreshing: Task<RepositoryTree?, Error>?
    private var blobReads: [String: Task<Data, Error>] = [:]

    init(provider: any GitProvider, context: GitProviderRequestContext, repository: GitRepositoryReference, branch: String,
         blobs: BlobCache, directory: URL?, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.provider = provider
        self.context = context
        self.repository = repository
        self.branch = branch
        self.blobs = blobs
        self.directory = directory
        self.now = now
    }

    nonisolated var canRead: Bool {
        provider.capabilities.contains(.snapshotRead) && provider.capabilities.contains(.treeList)
    }

    /// Whether the provider can answer a whole-folder text read in one request, which beats
    /// reading a long folder file by file the first time.
    nonisolated var providerReadsFolders: Bool { provider.capabilities.contains(.directoryTextRead) }

    /// The tree at the branch head, or nil when it cannot be read this way here.
    func tree() async throws -> RepositoryTree? {
        guard canRead else { return nil }
        if let until = unsupportedUntil, now() < until { return nil }
        if !ProviderAccess.fresh, let at = checkedAt, now() - at < Self.freshInterval {
            switch state {
            case .ready(let tree): return tree
            case .tooLarge: return nil
            case .empty: break
            }
        }
        if let running = refreshing { return try await running.value }
        let started = generation
        let task = Task { try await load(generation: started) }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    /// The next read looks the head up again. Call it after a commit of your own.
    func invalidate() {
        generation += 1
        checkedAt = nil
    }

    private func load(generation started: Int) async throws -> RepositoryTree? {
        let head: String
        do {
            head = try await ProviderAccess.$resource.withValue(nil) {
                try await provider.headCommit(repository: repository, branch: branch, context: context)
            }
        } catch GitPontError.unsupportedCapability {
            unsupportedUntil = now() + 300
            return nil
        }
        if generation == started { checkedAt = now() }
        switch state {
        case .ready(let tree) where tree.head == head: return tree
        case .tooLarge(let known) where known == head: return nil
        default: break
        }
        if let stored = readStored(head: head) {
            state = .ready(stored)
            return stored
        }
        let list: GitList<GitDirectoryEntry>
        do {
            list = try await ProviderAccess.$resource.withValue(nil) {
                try await provider.listTree(GitFileReference(repository: repository, path: "", ref: head), context: context)
            }
        } catch GitPontError.unsupportedCapability {
            unsupportedUntil = now() + 300
            return nil
        }
        guard !list.truncated else {
            state = .tooLarge(head: head)
            return nil
        }
        let tree = RepositoryTree(head: head, entries: list.items)
        state = .ready(tree)
        writeStored(tree)
        return tree
    }

    // MARK: Contents

    /// A file's bytes by its blob id: from disk when seen before, otherwise read once.
    func data(forBlob id: String) async throws -> Data {
        if let known = await blobs.data(for: id) { return known }
        if let running = blobReads[id] { return try await running.value }
        let task = Task { [provider, repository, context, blobs] () -> Data in
            let data = try await ProviderAccess.$resource.withValue(nil) {
                try await provider.readBlob(id: id, repository: repository, context: context)
            }
            await blobs.store(data, for: id)
            return data
        }
        blobReads[id] = task
        defer { blobReads[id] = nil }
        return try await task.value
    }

    /// Whether a blob is on disk already (so reading it costs no request).
    func hasBlob(_ id: String) async -> Bool { await blobs.contains(id) }

    /// Keep text a folder read returned, but only when it is what the id names: that read is
    /// of the branch as it is now, which may be a newer commit than the tree.
    func remember(text: String, forBlob id: String) async {
        let data = Data(text.utf8)
        guard Self.blobID(of: data) == id else { return }
        await blobs.store(data, for: id)
    }

    /// Git's id of a blob: the SHA-1 of its size and bytes.
    static func blobID(of data: Data) -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(data.count)\0".utf8))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Stored trees

    private struct Stored: Codable {
        var version = 1
        var head: String
        var rows: [Row]
    }

    private struct Row: Codable {
        var p: String
        var t: Int
        var i: String?
        var s: Int?
    }

    private var storedFile: URL? {
        guard let directory else { return nil }
        let key = [repository.instance.apiBaseURL.absoluteString, repository.namespace, repository.name, branch].joined(separator: "\n")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }

    private func readStored(head: String) -> RepositoryTree? {
        guard let file = storedFile, let data = try? Data(contentsOf: file),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.version == 1, stored.head == head else { return nil }
        let types: [GitDirectoryEntry.EntryType] = [.file, .directory, .symlink, .submodule]
        let entries = stored.rows.compactMap { row -> GitDirectoryEntry? in
            guard types.indices.contains(row.t) else { return nil }
            let name = String(row.p.split(separator: "/").last ?? "")
            return GitDirectoryEntry(name: name, path: row.p, type: types[row.t], size: row.s, id: row.i)
        }
        return RepositoryTree(head: head, entries: entries)
    }

    private func writeStored(_ tree: RepositoryTree) {
        guard let file = storedFile, let directory else { return }
        let types: [GitDirectoryEntry.EntryType: Int] = [.file: 0, .directory: 1, .symlink: 2, .submodule: 3]
        let rows = tree.entries.map { Row(p: $0.path, t: types[$0.type] ?? 0, i: $0.id, s: $0.size) }
        let stored = Stored(head: tree.head, rows: rows)
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(stored) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// The snapshots of the repositories this app reads, one per account, repository and branch.
final class RepositorySnapshotRegistry: @unchecked Sendable {
    static let shared = RepositorySnapshotRegistry(blobs: .shared, directory: defaultDirectory)

    static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("RepositorySnapshots", isDirectory: true)
    }

    private let blobs: BlobCache
    private let directory: URL?
    private let lock = NSLock()
    private var snapshots: [String: RepositorySnapshot] = [:]

    init(blobs: BlobCache, directory: URL?) {
        self.blobs = blobs
        self.directory = directory
    }

    func snapshot(provider: any GitProvider, context: GitProviderRequestContext,
                  repository: GitRepositoryReference, branch: String) -> RepositorySnapshot {
        let account = SHA256.hash(data: Data((context.credential?.accessToken ?? "").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let key = [account, repository.instance.apiBaseURL.absoluteString, repository.namespace, repository.name, branch].joined(separator: "|")
        return lock.withLock {
            if let known = snapshots[key] { return known }
            let made = RepositorySnapshot(provider: provider, context: context, repository: repository, branch: branch,
                                          blobs: blobs, directory: directory)
            snapshots[key] = made
            return made
        }
    }
}

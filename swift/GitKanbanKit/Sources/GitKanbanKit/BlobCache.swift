import Foundation

/// A persistent store of file contents by blob id.
///
/// A blob id names its content: the same id is the same bytes in every commit, branch and
/// clone, so a stored blob is never stale and is never asked for again. That makes it the one
/// kind of provider answer that can be kept without validating. Entries are plain files named
/// by id; the oldest are removed once the folder passes its capacity.
public actor BlobCache {
    /// The cache the app's repository snapshots share.
    public static let shared = BlobCache(directory: defaultDirectory)

    public static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("RepositoryBlobs", isDirectory: true)
    }

    /// Bigger files are not kept: pictures and attachments would push everything else out.
    public let maxBlobBytes: Int
    private let directory: URL
    private let capacityBytes: Int
    private var index: [String: (bytes: Int, lastUsed: Date)]?
    private var totalBytes = 0

    public init(directory: URL, maxBlobBytes: Int = 512 * 1_024, capacityBytes: Int = 64 * 1_048_576) {
        self.directory = directory
        self.maxBlobBytes = maxBlobBytes
        self.capacityBytes = capacityBytes
    }

    public func data(for id: String) -> Data? {
        guard Self.isValid(id) else { return nil }
        loadIndex()
        guard index?[id] != nil else { return nil }
        guard let data = try? Data(contentsOf: file(id)) else {
            remove(id)
            return nil
        }
        let now = Date()
        index?[id]?.lastUsed = now
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file(id).path)
        return data
    }

    public func contains(_ id: String) -> Bool {
        guard Self.isValid(id) else { return false }
        loadIndex()
        return index?[id] != nil
    }

    public func store(_ data: Data, for id: String) {
        guard Self.isValid(id), data.count <= maxBlobBytes else { return }
        loadIndex()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file(id), options: .atomic)
        } catch {
            remove(id)
            return
        }
        totalBytes += data.count - (index?[id]?.bytes ?? 0)
        index?[id] = (data.count, Date())
        evict()
    }

    /// Forget everything, on disk too. Call it when the account signs out.
    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        index = [:]
        totalBytes = 0
    }

    // MARK: Storage

    private func remove(_ id: String) {
        if let entry = index?.removeValue(forKey: id) { totalBytes -= entry.bytes }
        try? FileManager.default.removeItem(at: file(id))
    }

    private func evict() {
        guard totalBytes > capacityBytes, let entries = index else { return }
        for (id, _) in entries.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }) where totalBytes > capacityBytes {
            remove(id)
        }
    }

    /// Reads only file sizes and dates; contents are read when asked for.
    private func loadIndex() {
        guard index == nil else { return }
        var found: [String: (bytes: Int, lastUsed: Date)] = [:]
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        for url in files {
            let values = try? url.resourceValues(forKeys: Set(keys))
            found[url.lastPathComponent] = (values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
        }
        index = found
        totalBytes = found.values.reduce(0) { $0 + $1.bytes }
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id) }

    /// Ids become file names: only hexadecimal ones (what git uses) are accepted.
    private static func isValid(_ id: String) -> Bool {
        (8...64).contains(id.count) && id.allSatisfy { $0.isHexDigit }
    }
}

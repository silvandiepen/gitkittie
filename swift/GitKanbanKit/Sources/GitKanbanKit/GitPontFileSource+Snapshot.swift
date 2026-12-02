import Foundation
import GitKittieKit
import GitPontCore

/// Reads through the repository snapshot (`RepositorySnapshot`), when the source has one and
/// the provider can serve it: listings come from the one tree, file contents by blob id.
/// Every function answers nil when the snapshot cannot be used here, and the caller then
/// reads folder by folder as before. A failure of the lookup itself (offline, rate limited)
/// throws, because the same request would fail the old way too.
extension GitPontFileSource {
    /// A folder read from a bulk request when at most this many of its files are not on disk
    /// yet; more than that is cheaper as one folder read.
    static let blobReadsBeforeFolderRead = 8
    private static let concurrentBlobReads = 8

    func snapshotTree(_ path: String, _ action: String) async throws -> RepositoryTree? {
        guard let snapshot else { return nil }
        do { return try await snapshot.tree() } catch { throw Self.readable(error, path: path, action: action) }
    }

    func snapshotListing(_ directory: String) async throws -> [BoardFileEntry]? {
        guard let tree = try await snapshotTree(directory, "list") else { return nil }
        guard let items = tree.entries(in: full(directory)) else {
            throw Self.readable(GitPontError.notFound(directory), path: directory, action: "list")
        }
        return items.map { entry in
            // Keep returned paths source-relative so callers can feed them straight back.
            let relative = directory.isEmpty ? entry.name : "\(directory)/\(entry.name)"
            return BoardFileEntry(name: entry.name, path: relative, kind: entry.type == .directory ? .directory : .file)
        }
    }

    /// The file's bytes by blob id; nil when there is no snapshot, or no id to read by.
    func snapshotData(_ path: String) async throws -> Data? {
        guard let snapshot, let tree = try await snapshotTree(path, "read") else { return nil }
        guard let entry = tree.entry(at: full(path)), entry.type == .file else {
            throw Self.readable(GitPontError.notFound(path), path: path, action: "read")
        }
        guard let id = entry.id else { return nil }
        return try await described(path, "read") { try await snapshot.data(forBlob: id) }
    }

    func snapshotFiles(under directory: String) async -> [BoardFileEntry]? {
        guard let tree = try? await snapshotTree(directory, "list") else { return nil }
        let prefix = basePath.isEmpty ? "" : basePath + "/"
        return tree.files(under: full(directory)).map { entry in
            let relative = !prefix.isEmpty && entry.path.hasPrefix(prefix) ? String(entry.path.dropFirst(prefix.count)) : entry.path
            return BoardFileEntry(name: entry.name, path: relative, kind: .file)
        }
    }

    /// The text files directly in a folder. What is on disk costs nothing; what is not is read
    /// by blob id, or, for a long list on a provider that can, by one folder read whose texts
    /// are then kept under their ids.
    func snapshotTexts(in directory: String) async -> [String: String]? {
        guard let snapshot, let tree = try? await snapshotTree(directory, "read"),
              let items = tree.entries(in: full(directory)) else { return nil }
        let files = items.filter { $0.type == .file && $0.id != nil }
        var missing: [GitDirectoryEntry] = []  // not on disk yet
        for file in files where await !snapshot.hasBlob(file.id ?? "") { missing.append(file) }

        var texts: [String: String] = [:]
        if missing.count > Self.blobReadsBeforeFolderRead, snapshot.providerReadsFolders,
           let bulk = await bulkTexts(in: directory) {
            for file in missing {
                if let text = bulk[file.name], let id = file.id { await snapshot.remember(text: text, forBlob: id) }
            }
            texts = bulk
        }
        let wanted = files.filter { texts[$0.name] == nil }
        var index = 0
        while index < wanted.count {
            let batch = wanted[index..<min(index + Self.concurrentBlobReads, wanted.count)]
            index += batch.count
            let read = await withTaskGroup(of: (String, Data?).self) { group in
                for file in batch {
                    guard let id = file.id else { continue }
                    group.addTask { (file.name, try? await snapshot.data(forBlob: id)) }
                }
                var found: [(String, Data?)] = []
                for await pair in group { found.append(pair) }
                return found
            }
            // A blob that could not be read leaves the whole folder to the caller's file-by-file read.
            for (name, data) in read {
                guard let data else { return nil }
                if let text = String(data: data, encoding: .utf8) { texts[name] = text }
            }
        }
        return texts
    }

    /// The folder read of the provider, through the same path as before the snapshot.
    private func bulkTexts(in directory: String) async -> [String: String]? {
        guard provider.capabilities.contains(.directoryTextRead) else { return nil }
        let reference = GitFileReference(repository: repository, path: full(directory), ref: ref)
        return try? await ProviderAccess.$resource.withValue(resource(directory, .laneTexts)) {
            try await provider.readTextFiles(inDirectory: reference, context: context)
        }
    }
}

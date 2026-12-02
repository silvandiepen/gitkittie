import Foundation
import GitKittieKit

/// Keeps pictures out of a repository's history, under the board source the app already uses.
///
/// It sits between the provider and `BucketSource`, so the outbox sends through it and agents
/// (which use the provider source directly) go through it too. A write of a picture or other
/// binary file is handed to `MediaStore`: in a repo with `.gitkanban/media.json` the bytes are
/// uploaded first and only then a small pointer file is committed under the same path; a failed
/// upload throws and nothing is committed. Reading a pointer fetches the real bytes. Every other
/// call goes straight to the provider.
///
/// Because the outbox keeps the bytes of an unsent write and sends them through here, an
/// attachment made offline is not lost: it is uploaded and replaced by its pointer when sent.
struct MediaSource: BatchWritable, BulkTextSource, WebLinkingSource, TreeListingSource, VersionedBoardSource {
    let base: GitPontFileSource
    let handle: MediaStoreHandle

    /// Binary files only: the same rule the bucket uses (an extension that is not text).
    static func stores(_ path: String) -> Bool { BucketSource.offloads(path) }

    private func name(of path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }

    /// What to commit for `data` at `path`. Pictures are not recompressed here: the name was
    /// chosen by the caller, who did that already where it applies.
    private func prepared(_ data: Data, at path: String) async throws -> Data {
        guard Self.stores(path) else { return data }
        let stored = try await handle.current().store(data, name: name(of: path), keepOriginal: true)
        return stored.data
    }

    // MARK: Reading

    func list(_ directory: String) async throws -> [BoardFileEntry] { try await base.list(directory) }
    func readText(_ path: String) async throws -> String { try await base.readText(path) }
    func readTexts(in directory: String) async -> [String: String]? { await base.readTexts(in: directory) }
    func listFiles(under directory: String) async -> [BoardFileEntry]? { await base.listFiles(under: directory) }
    func webURL(forPath path: String) -> URL? { base.webURL(forPath: path) }
    func readVersioned(_ path: String) async throws -> (text: String, version: String?) { try await base.readVersioned(path) }

    func readData(_ path: String) async throws -> Data {
        let data = try await base.readData(path)
        guard MediaPointer.parse(data) != nil else { return data }
        return try await handle.current().resolve(data)
    }

    // MARK: Writing

    func write(path: String, text: String, message: String) async throws {
        try await base.write(path: path, text: text, message: message)
    }

    func write(path: String, text: String, ifVersion version: String?) async throws {
        try await base.write(path: path, text: text, ifVersion: version)
    }

    func write(path: String, text: String, ifVersion version: String?, message: String) async throws {
        try await base.write(path: path, text: text, ifVersion: version, message: message)
    }

    func writeData(path: String, data: Data, message: String) async throws {
        try await base.writeData(path: path, data: try await prepared(data, at: path), message: message)
    }

    func delete(path: String, message: String) async throws { try await base.delete(path: path, message: message) }

    func writeTexts(_ texts: [String: String], message: String) async throws -> Bool {
        try await base.writeTexts(texts, message: message)
    }

    func writeFiles(_ files: [String: Data], message: String) async throws -> Bool {
        var prepared: [String: Data] = [:]
        for (path, data) in files { prepared[path] = try await self.prepared(data, at: path) }
        return try await base.writeFiles(prepared, message: message)
    }

    func deleteFiles(_ paths: [String], message: String) async throws -> Bool {
        try await base.deleteFiles(paths, message: message)
    }
}

import AppKit
import Foundation
import os

/// A bookmark resolved to its URL. `stale` means macOS still grants access through it but wants
/// it saved again (after an OS upgrade, or when the item was replaced); `renewed` is the fresh
/// bookmark to save in its place, made while access was granted.
struct ResolvedBookmark: Sendable {
    var url: URL
    var stale: Bool
}

struct FolderAccessService: Sendable {
    func pickFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.prompt = "Add Folder"
        return panel.runModal() == .OK ? panel.url : nil
    }

    func pickPrivateKey() -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.prompt = "Choose SSH Key"
        panel.message = "Choose the private SSH key GitKittie Folder should use for GitHub pushes."
        return panel.runModal() == .OK ? panel.url : nil
    }

    func bookmarkData(for url: URL) throws -> Data {
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            return try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw FolderAccessError.bookmarkFailed(url.path, error.localizedDescription)
        }
    }

    private static let log = Logger(subsystem: "app.hakobs.gitfolder", category: "access")

    /// Resolves a security-scoped bookmark. A stale bookmark is not an error: it still opens the
    /// item, and the caller renews it with `renewedBookmark(for:)` while access is granted.
    func resolveBookmark(_ data: Data) throws -> ResolvedBookmark {
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        return ResolvedBookmark(url: url, stale: stale)
    }

    /// A fresh bookmark for `url`, made while its security scope is being accessed. Nil when
    /// macOS refuses one; the old bookmark then stays in use and renewal is tried at the next sync.
    func renewedBookmark(for url: URL) -> Data? {
        do {
            return try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            Self.log.error("could not renew the stale bookmark for \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func withSecurityScopedAccess<T>(for folder: SyncedFolder, operation: (URL) throws -> T) throws -> T {
        try withSecurityScopedAccess(for: folder) { url, _ in try operation(url) }
    }

    /// Runs `operation` with access to the folder. Its second argument is a renewed bookmark when
    /// the saved one was stale: the caller saves it on the folder so access keeps working.
    func withSecurityScopedAccess<T>(for folder: SyncedFolder, operation: (URL, Data?) throws -> T) throws -> T {
        let (url, stale) = try accessURL(for: folder)
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let renewed = stale && didStartAccessing ? renewedBookmark(for: url) : nil
        return try operation(url, renewed)
    }

    func withSecurityScopedAccess<T>(for folder: SyncedFolder, operation: (URL) async throws -> T) async throws -> T {
        let (url, _) = try accessURL(for: folder)
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing { url.stopAccessingSecurityScopedResource() }
        }
        return try await operation(url)
    }

    /// The URL to open for a folder and whether its bookmark is stale.
    private func accessURL(for folder: SyncedFolder) throws -> (URL, Bool) {
        guard let bookmarkData = folder.bookmarkData else {
            return (URL(fileURLWithPath: folder.localPath), false)
        }
        do {
            let resolved = try resolveBookmark(bookmarkData)
            return (resolved.url, resolved.stale)
        } catch {
            let configuredURL = URL(fileURLWithPath: folder.localPath)
            guard FileManager.default.fileExists(atPath: configuredURL.path) else {
                throw FolderAccessError.bookmarkInvalid(folder.localPath, error.localizedDescription)
            }
            // Development and migrated builds can carry a bookmark signed by a
            // different app build. Use the already-configured path when macOS
            // grants direct access; sandboxed builds will still fail safely at
            // the filesystem boundary and can ask the user to reconnect it.
            return (configuredURL, false)
        }
    }
}

enum FolderAccessError: LocalizedError, Sendable {
    case bookmarkFailed(String, String)
    case bookmarkInvalid(String, String)

    var errorDescription: String? {
        switch self {
        case .bookmarkFailed(let path, let details):
            "Could not save access to \(path). \(details)"
        case .bookmarkInvalid(let path, let details):
            "Folder access to \(path) needs to be refreshed. \(details)"
        }
    }
}

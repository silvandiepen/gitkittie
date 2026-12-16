import Foundation
import GitKittieKit

/// An HTML file of a review, ready to load: the page and the one folder the web view may read
/// (the request's folder, so the page's own audio, images, CSS and JS beside it load).
public struct ReviewWebPage: Equatable, Sendable {
    public let page: URL
    public let root: URL
    public init(page: URL, root: URL) { self.page = page; self.root = root }
}

/// What a review web page may navigate to. Agents write these pages, so the card never
/// follows a link out: it stays on files inside the request folder.
public enum ReviewWebPolicy {
    public enum Decision: Equatable, Sendable {
        /// Load it in the page's web view.
        case allow
        /// Hand it to the default browser (or mail client) and leave the card as it is.
        case openExternally
        /// Do nothing.
        case block
    }

    /// - Parameters:
    ///   - url: where the navigation goes.
    ///   - root: the request folder the page may read.
    ///   - isMainFrame: false for an iframe.
    ///   - isLinkClick: the user followed a link (or the page opened a window), not a load the
    ///     page started on its own.
    public static func decide(url: URL?, root: URL, isMainFrame: Bool, isLinkClick: Bool) -> Decision {
        guard let url else { return .block }
        switch url.scheme?.lowercased() {
        case "file":
            return contains(url, in: root) ? .allow : .block
        case "about", "data", "blob":
            return .allow
        case "http", "https", "mailto", "tel":
            // A frame the page embeds loads as it asks; a link out opens in the browser.
            if !isMainFrame && !isLinkClick { return .allow }
            return isLinkClick ? .openExternally : .block
        default:
            return .block
        }
    }

    /// Whether a file URL is the folder or inside it, after resolving `..` and symlinks.
    public static func contains(_ url: URL, in root: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// A pointer text where the page should be: the app cannot show it.
    public static func isPointer(_ data: Data) -> Bool {
        data.prefix(32).starts(with: Data("gitkittie-media".utf8))
    }
}

extension AppModel {
    private static let webPageFileLimit = 300
    private static let webPageByteLimit = 200 * 1024 * 1024

    /// An HTML item's page and the folder it may read. A request in a folder on this Mac is
    /// read in place. From a repository or server the whole request folder is downloaded into
    /// the caches folder (each file once, through the source, so bucket pointers resolve),
    /// because `loadFileURL(_:allowingReadAccessTo:)` needs the page's neighbours on disk.
    public func webPage(_ request: ReviewRequest, file: String) async -> ReviewWebPage? {
        guard let source = reviewSource(for: request), let path = request.assetPath(file),
              path.hasPrefix(request.folder + "/") else { return nil }
        if source is LocalFolderSource,
           let linking = source as? any AssetLinkingSource,
           let page = linking.assetURL(path), let root = linking.assetURL(request.folder) {
            guard let head = try? FileHandle(forReadingFrom: page).read(upToCount: 32),
                  !ReviewWebPolicy.isPointer(head) else { return nil }
            return ReviewWebPage(page: page, root: root)
        }
        let root = cachedAssetURL(request, path: request.folder)
        var budget = Self.webPageByteLimit
        var files = 0
        func fetch(_ path: String, depth: Int) async {
            guard let entries = try? await source.list(path) else { return }
            for entry in entries where files < Self.webPageFileLimit {
                if entry.kind == .directory {
                    if depth < 3 { await fetch(entry.path, depth: depth + 1) }
                    continue
                }
                guard let target = Self.contained(entry.path, in: request.folder, root: root),
                      !FileManager.default.fileExists(atPath: target.path),
                      let data = try? await source.readData(entry.path), data.count <= budget else { continue }
                budget -= data.count
                files += 1
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: target, options: .atomic)
            }
        }
        // The page first, so it shows even when the folder cannot be listed.
        let page = cachedAssetURL(request, path: path)
        if !FileManager.default.fileExists(atPath: page.path) {
            guard let data = try? await source.readData(path) else { return nil }
            try? FileManager.default.createDirectory(at: page.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: page, options: .atomic)
        }
        guard let head = try? FileHandle(forReadingFrom: page).read(upToCount: 32), !ReviewWebPolicy.isPointer(head) else {
            try? FileManager.default.removeItem(at: page)
            return nil
        }
        await fetch(request.folder, depth: 0)
        return ReviewWebPage(page: page, root: root)
    }

    /// The cached location of a source path under the request folder, `nil` if it is outside.
    private static func contained(_ path: String, in folder: String, root: URL) -> URL? {
        guard path.hasPrefix(folder + "/") else { return nil }
        let relative = String(path.dropFirst(folder.count + 1))
        guard !relative.split(separator: "/").contains("..") else { return nil }
        return root.appendingPathComponent(relative, isDirectory: false)
    }
}

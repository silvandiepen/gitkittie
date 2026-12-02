import Foundation
import GitKittieKit

/// Moves the pictures and attachments a board already holds in git into the media store.
///
/// Only files under `review/` and `attachments/` are looked at, and only those larger than
/// `minimumBytes` that are not pointers yet. The path of a migrated file never changes: the pointer
/// is written at the original path and records the real type (and the original name) in its own
/// lines, so no card or review file that names the file needs updating, whatever compression did
/// to the picture's type.
///
/// Safe to stop and to run twice: a pointer is only written after the media service has the
/// object, files that already are pointers are skipped, and the work is committed in batches of at
/// most `batchSize` files, so a failure leaves earlier batches committed and later files untouched.
public enum MediaMigration {
    public static let folders = ["review", "attachments"]
    public static let minimumBytes = 4 * 1024
    public static let batchSize = 50

    public struct Options: Equatable, Sendable {
        public var dryRun = false
        public var keepOriginal = false
        public var limit: Int?
        public init(dryRun: Bool = false, keepOriginal: Bool = false, limit: Int? = nil) {
            self.dryRun = dryRun
            self.keepOriginal = keepOriginal
            self.limit = limit
        }
    }

    /// Files and bytes of one kind of folder.
    public struct Tally: Equatable, Sendable {
        public var files = 0
        public var bytes = 0
        /// Dry run only: bytes the encoder would save in memory (nothing is written).
        public var savedBytes = 0
        public init() {}
    }

    public struct Report: Equatable, Sendable {
        public var dryRun = false
        /// Candidates (large, not yet pointers) by folder: `review`, `attachments`.
        public var candidates: [String: Tally] = [:]
        /// Files moved to the store (a real run) and the commits that made.
        public var migrated = 0
        public var commits = 0
        /// Bytes that went to the store (what was uploaded) and the bytes they were in git.
        public var uploadedBytes = 0
        public var originalBytes = 0
        /// Already pointers / not larger than `minimumBytes`.
        public var alreadyPointers = 0
        public var small = 0
        /// Not pictures and small enough to stay in git: left as they are.
        public var keptInRepo = 0
        /// Candidates left for another run (`--limit` reached, or a failure).
        public var remaining = 0
        /// A failure that stopped the run after committing what was done. Never holds a key.
        public var failure: String?
        public init() {}
    }

    /// The board's files, as the migration needs them. `commit` writes all the files in one commit.
    protocol Board: Sendable {
        func list(_ directory: String) async throws -> [BoardFileEntry]
        func readData(_ path: String) async throws -> Data
        func commit(_ files: [String: Data], message: String) async throws
    }

    /// Runs on a local board folder (a checkout). The folder is not a git client: the files are
    /// written, committing them is up to whoever tracks the folder.
    public static func run(
        folder: URL, options: Options = Options(),
        clientFactory: @escaping MediaStore.ClientFactory = { MediaStoreClient(config: $0) },
        cacheDirectory: URL? = nil,
        progress: @Sendable (String) -> Void = { _ in }
    ) async throws -> Report {
        let root = folder.standardizedFileURL
        let source = LocalFolderSource(root: root, securityScoped: false)
        let configURL = configURL(for: root)
        let store = MediaStore(
            loadConfig: { FileManager.default.fileExists(atPath: configURL.path) ? try Data(contentsOf: configURL) : nil },
            cacheDirectory: cacheDirectory, clientFactory: clientFactory)
        return try await run(board: FolderBoard(source: source), store: store, options: options, progress: progress)
    }

    /// A review's pictures are what the reviewer judges, often pixel by pixel (a font proof, a
    /// rendered asset), so they move to the store as they are. Attachments are compressed.
    static func keepsOriginal(_ kind: String, _ options: Options) -> Bool {
        options.keepOriginal || kind == "review"
    }

    /// The media settings belong to the repository, and a repository can hold several boards as
    /// folders. Given one board's folder, look in it and then in the folders above it.
    static func configURL(for board: URL) -> URL {
        var folder = board
        for _ in 0..<4 {
            let candidate = folder.appendingPathComponent(MediaConfig.path)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path { break }
            folder = parent
        }
        return board.appendingPathComponent(MediaConfig.path)
    }

    struct FolderBoard: Board {
        let source: LocalFolderSource
        func list(_ directory: String) async throws -> [BoardFileEntry] { try await source.list(directory) }
        func readData(_ path: String) async throws -> Data { try await source.readData(path) }
        func commit(_ files: [String: Data], message: String) async throws {
            for (path, data) in files.sorted(by: { $0.key < $1.key }) {
                try await source.writeData(path: path, data: data, message: message)
            }
        }
    }

    /// A git-hosted board: one commit per batch when the source can, else file by file.
    struct BatchBoard<Source: BatchWritable>: Board {
        let source: Source
        func list(_ directory: String) async throws -> [BoardFileEntry] { try await source.list(directory) }
        func readData(_ path: String) async throws -> Data { try await source.readData(path) }
        func commit(_ files: [String: Data], message: String) async throws {
            if try await source.writeFiles(files, message: message) { return }
            for (path, data) in files.sorted(by: { $0.key < $1.key }) {
                try await source.writeData(path: path, data: data, message: message)
            }
        }
    }

    static func run(board: some Board, store: MediaStore, options: Options,
                    progress: @Sendable (String) -> Void = { _ in }) async throws -> Report {
        var report = Report()
        report.dryRun = options.dryRun
        let usesStore = try await store.configuration() != nil
        if !options.dryRun, !usesStore {
            throw MediaMigrationError.storeOff
        }

        var work: [(path: String, kind: String, data: Data)] = []
        for kind in folders {
            for path in try await files(under: kind, board: board) {
                let data = try await board.readData(path)
                if MediaPointer.parse(data) != nil { report.alreadyPointers += 1; continue }
                if data.count <= minimumBytes { report.small += 1; continue }
                work.append((path, kind, data))
            }
        }
        for item in work {
            report.candidates[item.kind, default: Tally()].files += 1
            report.candidates[item.kind, default: Tally()].bytes += item.data.count
        }

        if options.dryRun {
            for item in work {
                let name = (item.path as NSString).lastPathComponent
                let encoded = MediaEncoder.encode(item.data, name: name, keepOriginal: keepsOriginal(item.kind, options))
                report.candidates[item.kind, default: Tally()].savedBytes += item.data.count - encoded.data.count
            }
            return report
        }

        // The limit counts files actually moved. Files that stay in git by rule (small
        // non-pictures) must not use it up, or a limited run could keep meeting the same ones
        // and never reach the rest.
        let queue = work
        let limit = options.limit.map { max(0, $0) }
        var taken = 0

        var batch: [String: Data] = [:]
        var batchOriginal = 0, batchUploaded = 0
        func flush() async throws {
            guard !batch.isEmpty else { return }
            try await board.commit(batch, message: "chore(media): move \(batch.count) file\(batch.count == 1 ? "" : "s") to the media store")
            report.migrated += batch.count
            report.commits += 1
            report.originalBytes += batchOriginal
            report.uploadedBytes += batchUploaded
            progress("Committed \(report.migrated) of \(queue.count) files.")
            batch = [:]; batchOriginal = 0; batchUploaded = 0
        }

        for (index, item) in queue.enumerated() {
            if let limit, taken >= limit {
                report.remaining += queue.count - index
                break
            }
            do {
                let name = (item.path as NSString).lastPathComponent
                // The returned name is ignored on purpose: the file keeps its path.
                let stored = try await store.store(item.data, name: name, keepOriginal: keepsOriginal(item.kind, options))
                guard let pointer = MediaPointer.parse(stored.data) else {
                    report.keptInRepo += 1 // a small non-picture: git keeps it as it is
                    continue
                }
                batch[item.path] = stored.data
                taken += 1
                batchOriginal += item.data.count
                batchUploaded += pointer.size
            } catch {
                // Nothing was stored for this file, so no pointer: commit the finished ones, stop.
                report.failure = Self.describe(error)
                report.remaining += queue.count - index
                try await flush()
                return report
            }
            if batch.count >= batchSize { try await flush() }
        }
        try await flush()
        return report
    }

    /// Every file under a folder, recursively, in path order. A folder that is not there is empty.
    static func files(under directory: String, board: some Board) async throws -> [String] {
        guard let entries = try? await board.list(directory) else { return [] }
        var found: [String] = []
        for entry in entries {
            switch entry.kind {
            case .file: found.append(entry.path)
            case .directory: found += try await files(under: entry.path, board: board)
            }
        }
        return found.sorted()
    }

    static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}

public enum MediaMigrationError: Error, Equatable, LocalizedError {
    case storeOff

    public var errorDescription: String? {
        switch self {
        case .storeOff:
            "This board has no .gitkanban/media.json, so there is no media store to move files to. Turn on Picture Storage for the board first (Tasks > board settings), then run this again. `--dry-run` works without it."
        }
    }
}

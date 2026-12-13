import Foundation
import GitKittieKit

// Export, import and backup (GKT-018). One JSON file holds boards and their tasks; every task
// carries its whole file text, so what comes back is what was there, unknown frontmatter
// included. Import never overwrites by itself: it plans first, and a task that exists and
// differs is kept unless the person chose to replace it.

public struct ExportedCard: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var status: String
    /// The lane folder it was in.
    public var lane: String
    /// The task's file name.
    public var file: String
    public var due: String?
    public var assignee: String?
    /// The task file as written.
    public var text: String

    public init(id: String, title: String, status: String, lane: String, file: String, due: String? = nil, assignee: String? = nil, text: String) {
        self.id = id; self.title = title; self.status = status; self.lane = lane; self.file = file
        self.due = due; self.assignee = assignee; self.text = text
    }
}

public struct ExportedBoard: Codable, Equatable, Sendable {
    /// The repository (`owner/name`, or the folder) the board is in.
    public var repo: String
    /// The board's folder in it.
    public var folder: String
    public var name: String
    public var cards: [ExportedCard]

    public init(repo: String, folder: String, name: String, cards: [ExportedCard]) {
        self.repo = repo; self.folder = folder; self.name = name; self.cards = cards
    }
    public var key: String { "\(repo)|\(folder)" }
}

public struct BoardExportFile: Codable, Equatable, Sendable {
    public static let formatName = "gitkittie-tasks-export"
    public static let currentVersion = 1
    public var format: String
    public var version: Int
    public var exportedAt: String
    public var boards: [ExportedBoard]

    public init(boards: [ExportedBoard], at date: Date = Date()) {
        format = Self.formatName; version = Self.currentVersion
        exportedAt = Review.timestamp(date); self.boards = boards
    }

    public var cardCount: Int { boards.reduce(0) { $0 + $1.cards.count } }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> BoardExportFile {
        let file: BoardExportFile
        do { file = try JSONDecoder().decode(BoardExportFile.self, from: data) }
        catch { throw BoardExportError.notAnExport }
        guard file.format == formatName else { throw BoardExportError.notAnExport }
        guard file.version <= currentVersion else { throw BoardExportError.newerVersion(file.version) }
        return file
    }
}

public enum BoardExportError: LocalizedError, Equatable {
    case notAnExport
    case newerVersion(Int)
    public var errorDescription: String? {
        switch self {
        case .notAnExport: return "This file is not a Tasks export."
        case .newerVersion(let version): return "This export is from a newer version of Tasks (format \(version)). Update the app to read it."
        }
    }
}

/// What importing one card would do.
public enum ImportAction: Equatable, Sendable {
    /// A task that is not on the board yet.
    case create
    /// The same task, the same text: nothing to do.
    case identical
    /// The task exists and differs: kept as it is, unless replacing was chosen.
    case differs
    /// No lane on the board matches the one it was in.
    case noLane
    /// A different task already has the file name in that lane.
    case nameTaken
}

public struct ImportItem: Equatable, Sendable, Identifiable {
    public var boardKey: String
    /// The board the card is written to.
    public var targetRepo: String
    public var targetFolder: String
    public var card: ExportedCard
    public var action: ImportAction
    /// The lane folder it goes to (a board may name its lanes differently).
    public var laneFolder: String?
    /// Where an existing task lives, for replacing it.
    public var existingPath: String?
    public var id: String { boardKey + "|" + card.id }
}

public struct ImportPlan: Equatable, Sendable {
    public var items: [ImportItem]
    /// Boards of the file that are not among the added boards.
    public var unmatchedBoards: [String]

    public func count(_ action: ImportAction) -> Int { items.filter { $0.action == action }.count }
    public var creating: Int { count(.create) }
    public var identical: Int { count(.identical) }
    public var differing: Int { count(.differs) }
    public var skipped: Int { count(.noLane) + count(.nameTaken) }

    /// "12 new · 3 differ (kept) · 40 unchanged · 1 skipped"
    public func summary(replacing: Bool = false) -> String {
        var parts: [String] = []
        parts.append("\(creating) new")
        if differing > 0 { parts.append("\(differing) differ" + (replacing ? " (replaced)" : " (kept)")) }
        parts.append("\(identical) unchanged")
        if skipped > 0 { parts.append("\(skipped) skipped") }
        return parts.joined(separator: " · ")
    }

    /// The items that are written for the choice made.
    public func toWrite(replacing: Bool) -> [ImportItem] {
        items.filter { $0.action == .create || ($0.action == .differs && replacing) }
    }
}

/// What the board already has, for planning an import.
public struct ImportTarget: Sendable {
    public struct Existing: Sendable { public var path: String; public var text: String
        public init(path: String, text: String) { self.path = path; self.text = text } }
    public var repo: String
    public var folder: String
    public var lanes: [Lane]
    /// Task id → its file.
    public var existing: [String: Existing]
    /// Every task file path in use (`folder/lane/file.md`), including the ones waiting in the outbox.
    public var usedPaths: Set<String>

    public init(repo: String, folder: String, lanes: [Lane], existing: [String: Existing], usedPaths: Set<String>) {
        self.repo = repo; self.folder = folder; self.lanes = lanes; self.existing = existing; self.usedPaths = usedPaths
    }
}

public enum BoardImportPlanner {
    /// Match each board of the file to a target (by repository and folder, else the one
    /// target given as `fallback` when the file has a single board) and decide per task.
    public static func plan(_ file: BoardExportFile, targets: [ImportTarget], fallback: ImportTarget? = nil) -> ImportPlan {
        var items: [ImportItem] = []
        var unmatched: [String] = []
        for board in file.boards {
            let target = targets.first { $0.repo == board.repo && $0.folder == board.folder }
                ?? (file.boards.count == 1 ? fallback : nil)
            guard let target else { unmatched.append(board.name); continue }
            var taken = target.usedPaths
            for card in board.cards {
                var item = ImportItem(boardKey: board.key, targetRepo: target.repo, targetFolder: target.folder, card: card, action: .create)
                if let existing = target.existing[card.id] {
                    item.existingPath = existing.path
                    item.action = normalised(existing.text) == normalised(card.text) ? .identical : .differs
                    items.append(item); continue
                }
                guard let lane = lane(for: card, in: target.lanes) else { item.action = .noLane; items.append(item); continue }
                item.laneFolder = lane.folder
                let path = [target.folder, lane.folder, card.file].filter { !$0.isEmpty }.joined(separator: "/")
                if taken.contains(path) { item.action = .nameTaken } else { taken.insert(path) }
                items.append(item)
            }
        }
        return ImportPlan(items: items, unmatchedBoards: unmatched)
    }

    /// The path an item is written to.
    public static func path(of item: ImportItem) -> String? {
        if let existing = item.existingPath { return existing }
        guard let lane = item.laneFolder else { return nil }
        return [item.targetFolder, lane, item.card.file].filter { !$0.isEmpty }.joined(separator: "/")
    }

    static func lane(for card: ExportedCard, in lanes: [Lane]) -> Lane? {
        let pipeline = lanes.filter { !$0.folder.isEmpty }
        return pipeline.first { $0.folder == card.lane } ?? pipeline.first { $0.status == card.status }
    }

    private static func normalised(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The daily backup: one file per day in a folder, the newest kept.
public enum BoardBackup {
    public static let prefix = "tasks-backup-"
    public static let keepDefault = 14

    public static func fileName(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%@%04d-%02d-%02d.json", prefix, c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The backups in `folder`, newest first.
    public static func existing(in folder: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public static func isDue(in folder: URL, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        !FileManager.default.fileExists(atPath: folder.appendingPathComponent(fileName(for: now, calendar: calendar)).path)
    }

    /// Write today's backup and remove the oldest beyond `keep`. Returns the file written.
    @discardableResult
    public static func write(_ file: BoardExportFile, to folder: URL, now: Date = Date(), calendar: Calendar = .current, keep: Int = keepDefault) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName(for: now, calendar: calendar))
        try file.encoded().write(to: url, options: .atomic)
        prune(folder, keep: keep)
        return url
    }

    public static func prune(_ folder: URL, keep: Int = keepDefault) {
        for old in existing(in: folder).dropFirst(max(keep, 1)) { try? FileManager.default.removeItem(at: old) }
    }
}

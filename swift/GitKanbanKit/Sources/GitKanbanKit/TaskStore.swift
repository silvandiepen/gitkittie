#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GitKittieKit
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

// The local store: one SQLite file per device, in the App Group container, shared by the
// app, its extensions and the agent server in the app.
//
// Git stays the source of truth. The store holds the last copy read of each file and
// folder (so a board renders at once on launch and works offline), the HTTP validators
// (so a refresh is a conditional request that GitHub does not charge when nothing
// changed), an index of the cards for search and cross-board views, the history of
// card field changes, and the provider's rate-limit budget. Writes that are not sent yet
// stay in the outbox (`Outbox.swift`), never only here: losing this file loses nothing
// that git or the outbox does not still have, so a damaged file is rebuilt from scratch.
//
// WAL mode with a busy timeout lets several processes read and write it at once.

/// A card as the index holds it.
public struct StoredCard: Sendable, Equatable {
    public var repo: String
    public var path: String
    public var board: String
    public var lane: String
    public var id: String
    public var title: String
    public var status: String?
    public var assignee: String?
    public var priority: String?
    public var due: String?
    public var labels: [String]
    public var updatedAt: String?
    /// The change on this device is not on the server yet.
    public var pending: Bool
    /// `type:` of the task.
    public var type: String? = nil
    /// The scalar frontmatter the index keeps (claim, blocked, and the board's own short fields), by key.
    public var fields: [String: String] = [:]
}

/// One field of a card that changed: from this device (`local`) or seen in git (`git`).
public struct CardHistoryEntry: Sendable, Equatable {
    public var cardID: String
    public var field: String
    public var old: String?
    public var new: String?
    public var at: Date
    public var who: String?
    public var origin: String
}

/// The rate-limit budget an account last reported, and how many calls it was charged
/// this hour on this device.
public struct ProviderBudget: Sendable, Equatable {
    public var limit: Int?
    public var remaining: Int?
    public var resetAt: Date?
    public var callsThisHour: Int
    public var freeThisHour: Int

    /// Below this share of the limit, background refreshes slow down.
    public var isLow: Bool { share.map { $0 < 0.2 } ?? false }
    /// Below this share, background refreshes stop until the reset.
    public var isExhausted: Bool { share.map { $0 < 0.05 } ?? false }
    private var share: Double? {
        guard let limit, limit > 0, let remaining, resetAt.map({ $0 > Date() }) ?? true else { return nil }
        return Double(remaining) / Double(limit)
    }
}

/// What the Storage line shows.
public struct StoreDiagnostics: Sendable, Equatable {
    public var bytes: Int64
    public var cards: Int
    public var lastSync: Date?
}

struct TaskStoreError: LocalizedError {
    let message: String
    /// SQLite's result code, when it was SQLite that failed.
    var code: Int32 = SQLITE_ERROR
    var errorDescription: String? { message }
    var isCorrupt: Bool { code & 0xFF == SQLITE_CORRUPT || code & 0xFF == SQLITE_NOTADB }
    var isBusy: Bool { code & 0xFF == SQLITE_BUSY || code & 0xFF == SQLITE_LOCKED }

    init(message: String, code: Int32 = SQLITE_ERROR) {
        self.message = message
        self.code = code
    }

    init(_ db: OpaquePointer) {
        self.init(message: String(cString: sqlite3_errmsg(db)), code: sqlite3_extended_errcode(db))
    }
}

actor TaskStore {
    let url: URL
    private var db: OpaquePointer?
    private static let schemaVersion = 1

    init(url: URL) {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    deinit { if let db { sqlite3_close_v2(db) } }

    // MARK: Opening

    /// The connection, opened on first use. A file that is damaged (not a database, or
    /// failing its check) is removed and a new one made: everything in it can be read
    /// again. Another process opening or writing it at the same moment only means waiting.
    private func connection() throws -> OpaquePointer {
        if let db { return db }
        var rebuilt = false
        var attempt = 0
        while true {
            do {
                let opened = try open()
                db = opened
                return opened
            } catch let error as TaskStoreError where error.isCorrupt && !rebuilt {
                rebuild()
                rebuilt = true
            } catch let error as TaskStoreError where error.isBusy && attempt < 100 {
                attempt += 1
                usleep(20_000)
            }
        }
    }

    private func open() throws -> OpaquePointer {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let error = handle.map { TaskStoreError($0) } ?? TaskStoreError(message: "cannot open")
            if let handle { sqlite3_close_v2(handle) }
            throw error
        }
        sqlite3_busy_timeout(handle, 5_000)
        do {
            try Self.exec(handle, "PRAGMA journal_mode=WAL")
            try Self.exec(handle, "PRAGMA synchronous=NORMAL")
            let check = try Self.scalar(handle, "PRAGMA quick_check")
            guard check == "ok" else { throw TaskStoreError(message: "the store failed its check: \(check ?? "")", code: SQLITE_CORRUPT) }
            try Self.migrate(handle)
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
        return handle
    }

    /// Remove the file and its journal so the next open starts empty.
    private func rebuild() {
        if let db { sqlite3_close_v2(db) }
        db = nil
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    private static func migrate(_ db: OpaquePointer) throws {
        let version = Int(try scalar(db, "PRAGMA user_version") ?? "0") ?? 0
        guard version < schemaVersion else { return }
        try exec(db, """
        BEGIN IMMEDIATE;
        CREATE TABLE IF NOT EXISTS files(
            repo TEXT NOT NULL, path TEXT NOT NULL, sha TEXT NOT NULL, content BLOB NOT NULL, fetched_at REAL NOT NULL,
            PRIMARY KEY(repo, path)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS listings(
            repo TEXT NOT NULL, dir TEXT NOT NULL, entries TEXT NOT NULL, fetched_at REAL NOT NULL,
            PRIMARY KEY(repo, dir)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS cards(
            repo TEXT NOT NULL, path TEXT NOT NULL, board TEXT NOT NULL, lane TEXT NOT NULL, card_id TEXT NOT NULL,
            title TEXT NOT NULL, status TEXT, assignee TEXT, priority TEXT, type TEXT, due TEXT, labels TEXT,
            updated_at TEXT, fields TEXT NOT NULL, sha TEXT NOT NULL, pending INTEGER NOT NULL DEFAULT 0,
            indexed_at REAL NOT NULL, PRIMARY KEY(repo, path));
        CREATE INDEX IF NOT EXISTS cards_due ON cards(due) WHERE due IS NOT NULL;
        CREATE INDEX IF NOT EXISTS cards_assignee ON cards(assignee) WHERE assignee IS NOT NULL;
        CREATE INDEX IF NOT EXISTS cards_lane ON cards(repo, board, lane);
        CREATE INDEX IF NOT EXISTS cards_updated ON cards(updated_at);
        CREATE INDEX IF NOT EXISTS cards_id ON cards(card_id);
        CREATE VIRTUAL TABLE IF NOT EXISTS cards_fts USING fts5(
            card_id, title, body, labels, repo UNINDEXED, path UNINDEXED, tokenize = 'unicode61 remove_diacritics 2');
        CREATE TABLE IF NOT EXISTS card_history(
            id INTEGER PRIMARY KEY, repo TEXT NOT NULL, path TEXT NOT NULL, card_id TEXT NOT NULL, field TEXT NOT NULL,
            old TEXT, new TEXT, at REAL NOT NULL, who TEXT, origin TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS card_history_card ON card_history(repo, card_id, at);
        CREATE TABLE IF NOT EXISTS http_cache(
            key TEXT PRIMARY KEY, etag TEXT NOT NULL, status INTEGER NOT NULL, headers TEXT NOT NULL, body BLOB NOT NULL,
            listing_version TEXT, stored_at REAL NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS budget(
            account TEXT PRIMARY KEY, lim INTEGER, remaining INTEGER, reset_at REAL, updated_at REAL NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS calls(
            account TEXT NOT NULL, hour INTEGER NOT NULL, charged INTEGER NOT NULL DEFAULT 0, free INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(account, hour)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS syncs(
            repo TEXT NOT NULL, board TEXT NOT NULL, synced_at REAL NOT NULL, PRIMARY KEY(repo, board)) WITHOUT ROWID;
        PRAGMA user_version = \(schemaVersion);
        COMMIT;
        """)
    }

    // MARK: Statements

    private enum Value {
        case text(String?), blob(Data), int(Int64), real(Double), null
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            let code = sqlite3_extended_errcode(db)
            sqlite3_free(error)
            if sql.hasPrefix("BEGIN") || sql.contains("\nCOMMIT") { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            throw TaskStoreError(message: message, code: code)
        }
    }

    private static func scalar(_ db: OpaquePointer, _ sql: String) throws -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw TaskStoreError(db) }
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            if step == SQLITE_DONE { return nil }
            throw TaskStoreError(db)
        }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Run a statement; `row` is called for each result row.
    private func run(_ sql: String, _ values: [Value] = [], row: ((OpaquePointer) -> Void)? = nil) throws {
        let db = try connection()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            let error = TaskStoreError(db)
            if error.isCorrupt { rebuild() }
            throw error
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text?): sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .text(nil), .null: sqlite3_bind_null(statement, index)
            case .blob(let data):
                _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), Self.transient) }
            case .int(let number): sqlite3_bind_int64(statement, index, number)
            case .real(let number): sqlite3_bind_double(statement, index, number)
            }
        }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW { row?(statement); continue }
            if step == SQLITE_DONE { return }
            let error = TaskStoreError(db)
            if error.isCorrupt { rebuild() }
            throw error
        }
    }

    /// Several statements as one transaction, so another process never sees half of it.
    private func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private static func data(_ statement: OpaquePointer, _ column: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    // MARK: Files and listings

    /// The git blob id of some bytes, the same id a host's tree names it by.
    nonisolated static func blobSHA(_ data: Data) -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(data.count)\0".utf8))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The last copy of a file read from the host.
    func file(repo: String, path: String) -> Data? {
        var found: Data?
        try? run("SELECT content FROM files WHERE repo = ? AND path = ?", [.text(repo), .text(path)]) { found = Self.data($0, 0) }
        return found
    }

    /// Every stored file directly in a folder: file name → text.
    func texts(repo: String, in directory: String) -> [String: String] {
        let prefix = directory.isEmpty ? "" : directory + "/"
        var result: [String: String] = [:]
        try? run("SELECT path, content FROM files WHERE repo = ? AND path >= ? AND path < ?",
                 [.text(repo), .text(prefix), .text(prefix + "\u{FFFF}")]) { row in
            guard let path = Self.text(row, 0) else { return }
            let name = String(path.dropFirst(prefix.count))
            guard !name.contains("/"), let text = String(data: Self.data(row, 1), encoding: .utf8) else { return }
            result[name] = text
        }
        return result
    }

    /// Keep the host's copy of a file. A card file is indexed too, and any field that
    /// differs from what the index had is history seen in git.
    func storeFile(repo: String, path: String, data: Data) {
        let sha = Self.blobSHA(data)
        try? transaction {
            var known: String?
            try run("SELECT sha FROM files WHERE repo = ? AND path = ?", [.text(repo), .text(path)]) { known = Self.text($0, 0) }
            guard known != sha else { return }
            try run("INSERT OR REPLACE INTO files(repo, path, sha, content, fetched_at) VALUES(?, ?, ?, ?, ?)",
                    [.text(repo), .text(path), .text(sha), .blob(data), .real(Date().timeIntervalSince1970)])
            if let text = String(data: data, encoding: .utf8) {
                try index(repo: repo, path: path, text: text, sha: sha, pending: false, who: nil, origin: "git")
            }
        }
    }

    /// Whether the host had this file when it was last read.
    func hasFile(repo: String, path: String) -> Bool {
        var found = false
        try? run("SELECT 1 FROM files WHERE repo = ? AND path = ?", [.text(repo), .text(path)]) { _ in found = true }
        return found
    }

    func removeFile(repo: String, path: String) {
        try? transaction {
            try run("DELETE FROM files WHERE repo = ? AND path = ?", [.text(repo), .text(path)])
            try removeCard(repo: repo, path: path)
        }
    }

    func listing(repo: String, directory: String) -> [BoardFileEntry]? {
        var found: [BoardFileEntry]?
        try? run("SELECT entries FROM listings WHERE repo = ? AND dir = ?", [.text(repo), .text(directory)]) { row in
            guard let json = Self.text(row, 0), let raw = try? JSONDecoder().decode([ListedEntry].self, from: Data(json.utf8)) else { return }
            found = raw.map { BoardFileEntry(name: $0.name, path: $0.path, kind: $0.isDirectory ? .directory : .file) }
        }
        return found
    }

    private struct ListedEntry: Codable { let name: String; let path: String; let isDirectory: Bool }

    /// Keep a folder's listing. A card that is no longer in it is gone from the index,
    /// unless `keeping` names it (a change of this device's that is not sent yet).
    func storeListing(repo: String, directory: String, entries: [BoardFileEntry], keeping: Set<String> = []) {
        let raw = entries.map { ListedEntry(name: $0.name, path: $0.path, isDirectory: $0.kind == .directory) }
        guard let json = try? JSONEncoder().encode(raw) else { return }
        let present = Set(entries.map(\.path)).union(keeping)
        try? transaction {
            try run("INSERT OR REPLACE INTO listings(repo, dir, entries, fetched_at) VALUES(?, ?, ?, ?)",
                    [.text(repo), .text(directory), .text(String(decoding: json, as: UTF8.self)), .real(Date().timeIntervalSince1970)])
            let prefix = directory.isEmpty ? "" : directory + "/"
            var gone: [String] = []
            try run("SELECT path FROM cards WHERE repo = ? AND path >= ? AND path < ?",
                    [.text(repo), .text(prefix), .text(prefix + "\u{FFFF}")]) { row in
                guard let path = Self.text(row, 0), !path.dropFirst(prefix.count).contains("/"), !present.contains(path) else { return }
                gone.append(path)
            }
            for path in gone {
                try run("DELETE FROM files WHERE repo = ? AND path = ?", [.text(repo), .text(path)])
                try removeCard(repo: repo, path: path)
            }
        }
    }

    // MARK: Cards

    /// Whether a path is where a card lives: a Markdown file in a lane folder, not a
    /// board's README, a page, an attachment or a review request.
    nonisolated static func isCardPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, let name = parts.last, name.hasSuffix(".md"), name != "README.md", !name.hasPrefix("00-"),
              name != Review.fileName else { return false }
        return !parts.dropLast().contains { $0 == "docs" || $0 == "attachments" || $0 == Review.defaultReviewPath || $0.hasPrefix(".") }
    }

    /// The fields the index keeps of a card, from its text: nil when it is not a card.
    nonisolated static func fields(of text: String, path: String) -> (card: Card, values: [String: String])? {
        guard isCardPath(path) else { return nil }
        let (frontmatter, _) = BoardMarkdown.splitFrontmatter(text)
        guard frontmatter != nil else { return nil }
        let name = path.split(separator: "/").last.map(String.init)
        let card = BoardStore.parseCard(text: text, fileName: name, fieldSource: nil)
        guard !card.fields.id.isEmpty || !card.fields.title.isEmpty else { return nil }
        let f = card.fields
        var values: [String: String] = ["title": f.title, "status": f.status]
        values["priority"] = f.priority
        values["type"] = f.type
        values["epic"] = f.epic
        values["product"] = f.product
        values["assignee"] = f.assignee
        values["due"] = f.due
        values["order"] = f.order
        if !f.tags.isEmpty { values["tags"] = f.tags.joined(separator: ", ") }
        // What filters need: who holds the task, whether it is blocked, and the board's own short fields
        // (enumerations such as `severity`). Timestamps and long text stay out: they change often and filter nothing.
        for key in ["picked_up_by", "claim_expires_at", "blocked"] {
            if let value = card.fields.metadata[key] { values[key] = Self.text(of: value) }
        }
        let skipped: Set<String> = ["picked_up_at", "last_heartbeat_at", "working_branch", "claim_expires_at", "picked_up_by", "blocked"]
        for (key, value) in card.fields.metadata where values[key] == nil && !skipped.contains(key) && !key.hasSuffix("_at") {
            if case .string(let text) = value, !text.isEmpty, text.count <= 40, !text.contains("\n") { values[key] = text }
            if case .boolean(let flag) = value { values[key] = flag ? "true" : "false" }
        }
        values["lane"] = path.split(separator: "/").dropLast().last.map(String.init)
        values["body"] = card.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return (card, values)
    }

    nonisolated private static func text(of value: CardMetadataValue) -> String? {
        switch value {
        case .string(let text): return text.isEmpty ? nil : text
        case .boolean(let flag): return flag ? "true" : "false"
        case .number(let number): return String(number)
        case .date(let date): return Review.timestamp(date)
        }
    }

    private func index(repo: String, path: String, text: String, sha: String, pending: Bool, who: String?, origin: String) throws {
        guard let (card, values) = Self.fields(of: text, path: path) else { return }
        // The host's copy of a path with a change still waiting is never stored
        // (`OutboxSource` reads the waiting change instead), so what arrives here is newer.
        var previous: [String: String]?
        try run("SELECT fields FROM cards WHERE repo = ? AND path = ?", [.text(repo), .text(path)]) { row in
            previous = Self.text(row, 0).flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
        }
        let id = card.id
        let parts = path.split(separator: "/").map(String.init)
        let lane = parts.count >= 2 ? parts[parts.count - 2] : ""
        let board = parts.dropLast(2).joined(separator: "/")
        // A card that moved to another lane is the same card at a new path: its history
        // goes on, with the lane change in it.
        if previous == nil {
            var moved: (path: String, fields: [String: String])?
            try run("SELECT path, fields FROM cards WHERE repo = ? AND board = ? AND card_id = ? AND path <> ? LIMIT 1",
                    [.text(repo), .text(board), .text(id), .text(path)]) { row in
                guard let old = Self.text(row, 0),
                      let fields = Self.text(row, 1).flatMap({ try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) })
                else { return }
                moved = (old, fields)
            }
            if let moved {
                previous = moved.fields
                try removeCard(repo: repo, path: moved.path)
            }
        }
        let json = String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
        try run("""
            INSERT OR REPLACE INTO cards(repo, path, board, lane, card_id, title, status, assignee, priority, type, due, labels,
                                         updated_at, fields, sha, pending, indexed_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(repo), .text(path), .text(board), .text(lane), .text(id), .text(card.fields.title), .text(card.fields.status),
                  .text(card.fields.assignee), .text(card.fields.priority), .text(card.fields.type), .text(card.fields.due),
                  .text(card.fields.tags.joined(separator: ",")), .text(card.fields.updatedAt), .text(json), .text(sha),
                  .int(pending ? 1 : 0), .real(Date().timeIntervalSince1970)])
        try run("DELETE FROM cards_fts WHERE repo = ? AND path = ?", [.text(repo), .text(path)])
        try run("INSERT INTO cards_fts(card_id, title, body, labels, repo, path) VALUES(?, ?, ?, ?, ?, ?)",
                [.text(id), .text(card.fields.title), .text(card.body), .text(card.fields.tags.joined(separator: " ")),
                 .text(repo), .text(path)])
        guard let previous else { return }
        let now = Date().timeIntervalSince1970
        for field in Set(previous.keys).union(values.keys).sorted() where previous[field] != values[field] {
            try run("INSERT INTO card_history(repo, path, card_id, field, old, new, at, who, origin) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    [.text(repo), .text(path), .text(id), .text(field), .text(previous[field]), .text(values[field]),
                     .real(now), .text(who), .text(origin)])
        }
    }

    private func removeCard(repo: String, path: String) throws {
        try run("DELETE FROM cards WHERE repo = ? AND path = ?", [.text(repo), .text(path)])
        try run("DELETE FROM cards_fts WHERE repo = ? AND path = ?", [.text(repo), .text(path)])
    }

    /// A change made on this device: the index shows it at once (pending until the host
    /// has it), with a history row per changed field.
    func recordLocalWrite(repo: String, path: String, data: Data?, who: String?) {
        try? transaction {
            guard let data else {
                try removeCard(repo: repo, path: path)
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            try index(repo: repo, path: path, text: text, sha: Self.blobSHA(data), pending: true, who: who, origin: "local")
        }
    }

    /// The card at a path, as indexed.
    func card(repo: String, path: String) -> StoredCard? {
        cards(where: "repo = ? AND path = ?", [.text(repo), .text(path)]).first
    }

    /// Cards with a due date up to `through` (ISO day or timestamp), soonest first.
    func cardsDue(through: String, limit: Int = 200) -> [StoredCard] {
        cards(where: "due IS NOT NULL AND due <> '' AND due <= ? ORDER BY due LIMIT \(limit)", [.text(through)])
    }

    /// The cards assigned to someone, most recently updated first.
    func cards(assignee: String, limit: Int = 200) -> [StoredCard] {
        cards(where: "assignee = ? ORDER BY updated_at DESC LIMIT \(limit)", [.text(assignee)])
    }

    /// Every card of a board, all lanes.
    func cards(repo: String, board: String) -> [StoredCard] {
        cards(where: "repo = ? AND board = ? ORDER BY path", [.text(repo), .text(board)])
    }

    /// Cards of every board that are not finished and are due, in progress or changed lately,
    /// for Home: a bounded read, newest change first.
    func homeCandidates(updatedSince: String, limit: Int = 600) -> [StoredCard] {
        cards(where: """
            (due IS NOT NULL AND due <> '') OR lower(status) IN ('in-progress', 'in_progress', 'inprogress', 'doing', 'started', 'active', 'wip')
            OR updated_at >= ? ORDER BY updated_at DESC LIMIT \(limit)
            """, [.text(updatedSince)])
    }

    /// Every card of every board read on this device, for filtering in memory (a few thousand rows at most).
    func allCards(limit: Int = 20_000) -> [StoredCard] {
        cards(where: "1 = 1 ORDER BY updated_at DESC LIMIT \(limit)", [])
    }

    /// The cards of one lane of a board.
    func cards(repo: String, board: String, lane: String) -> [StoredCard] {
        cards(where: "repo = ? AND board = ? AND lane = ? ORDER BY path", [.text(repo), .text(board), .text(lane)])
    }

    private func cards(where clause: String, _ values: [Value]) -> [StoredCard] {
        var result: [StoredCard] = []
        try? run("""
            SELECT repo, path, board, lane, card_id, title, status, assignee, priority, due, labels, updated_at, pending, type, json_remove(fields, '$.body')
            FROM cards WHERE \(clause)
            """, values) { row in result.append(Self.storedCard(row)) }
        return result
    }

    private static func storedCard(_ row: OpaquePointer, offset: Int32 = 0) -> StoredCard {
        StoredCard(repo: text(row, offset) ?? "", path: text(row, offset + 1) ?? "", board: text(row, offset + 2) ?? "",
                   lane: text(row, offset + 3) ?? "", id: text(row, offset + 4) ?? "", title: text(row, offset + 5) ?? "",
                   status: text(row, offset + 6), assignee: text(row, offset + 7), priority: text(row, offset + 8),
                   due: text(row, offset + 9),
                   labels: (text(row, offset + 10) ?? "").split(separator: ",").map(String.init),
                   updatedAt: text(row, offset + 11), pending: sqlite3_column_int(row, offset + 12) != 0,
                   type: text(row, offset + 13),
                   fields: text(row, offset + 14).flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:])
    }

    /// Full-text search over ids, titles, bodies and labels. Every word must match, the
    /// last one as a prefix (search as you type). Best match first.
    func search(_ query: String, limit: Int = 50) -> [StoredCard] {
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.isEmpty else { return [] }
        let match = words.enumerated().map { offset, word in
            "\"\(word)\"" + (offset == words.count - 1 ? "*" : "")
        }.joined(separator: " ")
        var result: [StoredCard] = []
        try? run("""
            SELECT c.repo, c.path, c.board, c.lane, c.card_id, c.title, c.status, c.assignee, c.priority, c.due, c.labels,
                   c.updated_at, c.pending, c.type, json_remove(c.fields, '$.body')
            FROM cards_fts f JOIN cards c ON c.repo = f.repo AND c.path = f.path
            WHERE cards_fts MATCH ? ORDER BY bm25(cards_fts, 10.0, 5.0, 1.0, 3.0) LIMIT \(limit)
            """, [.text(match)]) { row in result.append(Self.storedCard(row)) }
        return result
    }

    /// What changed on a card, oldest first.
    func history(repo: String, cardID: String) -> [CardHistoryEntry] {
        var result: [CardHistoryEntry] = []
        try? run("SELECT card_id, field, old, new, at, who, origin FROM card_history WHERE repo = ? AND card_id = ? ORDER BY at, id",
                 [.text(repo), .text(cardID)]) { row in
            result.append(CardHistoryEntry(cardID: Self.text(row, 0) ?? "", field: Self.text(row, 1) ?? "", old: Self.text(row, 2),
                                           new: Self.text(row, 3), at: Date(timeIntervalSince1970: sqlite3_column_double(row, 4)),
                                           who: Self.text(row, 5), origin: Self.text(row, 6) ?? ""))
        }
        return result
    }

    // MARK: Syncs

    func noteSynced(repo: String, board: String, at date: Date = Date()) {
        try? run("INSERT OR REPLACE INTO syncs(repo, board, synced_at) VALUES(?, ?, ?)",
                 [.text(repo), .text(board), .real(date.timeIntervalSince1970)])
    }

    func lastSynced(repo: String? = nil, board: String? = nil) -> Date? {
        var found: Double?
        if let repo, let board {
            try? run("SELECT synced_at FROM syncs WHERE repo = ? AND board = ?", [.text(repo), .text(board)]) { found = sqlite3_column_double($0, 0) }
        } else {
            try? run("SELECT MAX(synced_at) FROM syncs") { row in
                if sqlite3_column_type(row, 0) != SQLITE_NULL { found = sqlite3_column_double(row, 0) }
            }
        }
        return found.map(Date.init(timeIntervalSince1970:))
    }

    func diagnostics() -> StoreDiagnostics {
        let bytes = ["", "-wal"].reduce(Int64(0)) { total, suffix in
            total + ((try? FileManager.default.attributesOfItem(atPath: url.path + suffix)[.size] as? Int64) ?? 0)
        }
        var cards = 0
        try? run("SELECT COUNT(*) FROM cards") { cards = Int(sqlite3_column_int64($0, 0)) }
        return StoreDiagnostics(bytes: bytes, cards: cards, lastSync: lastSynced())
    }

    // MARK: HTTP validators

    struct CachedResponse: Sendable {
        let etag: String
        let status: Int
        let headers: [String: String]
        let body: Data
        let listingVersion: String?
    }

    func response(for key: String) -> CachedResponse? {
        var found: CachedResponse?
        try? run("SELECT etag, status, headers, body, listing_version FROM http_cache WHERE key = ?", [.text(key)]) { row in
            let headers = Self.text(row, 2).flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
            found = CachedResponse(etag: Self.text(row, 0) ?? "", status: Int(sqlite3_column_int(row, 1)), headers: headers,
                                   body: Self.data(row, 3), listingVersion: Self.text(row, 4))
        }
        return found
    }

    private var responsesSinceTrim = 0

    func storeResponse(_ response: CachedResponse, for key: String) {
        guard let headers = try? JSONEncoder().encode(response.headers) else { return }
        responsesSinceTrim += 1
        if responsesSinceTrim >= 500 {
            responsesSinceTrim = 0
            trimResponses()
        }
        try? run("INSERT OR REPLACE INTO http_cache(key, etag, status, headers, body, listing_version, stored_at) VALUES(?, ?, ?, ?, ?, ?, ?)",
                 [.text(key), .text(response.etag), .int(Int64(response.status)), .text(String(decoding: headers, as: UTF8.self)),
                  .blob(response.body), .text(response.listingVersion), .real(Date().timeIntervalSince1970)])
    }

    func removeResponses(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        try? transaction {
            for key in keys { try run("DELETE FROM http_cache WHERE key = ?", [.text(key)]) }
        }
    }

    /// Keep the validator cache to a size: the oldest go first.
    func trimResponses(keeping count: Int = 4_000) {
        try? run("DELETE FROM http_cache WHERE key NOT IN (SELECT key FROM http_cache ORDER BY stored_at DESC LIMIT \(count))")
    }

    // MARK: Budget

    /// One request reached the host: charged, or answered 304 (free on GitHub).
    /// `limit`, `remaining` and `reset` are what the response said, when it said it.
    func recordCall(account: String, charged: Bool, limit: Int?, remaining: Int?, reset: Date?, at date: Date = Date()) {
        let hour = Int64(date.timeIntervalSince1970 / 3_600)
        try? transaction {
            try run("""
                INSERT INTO calls(account, hour, charged, free) VALUES(?, ?, ?, ?)
                ON CONFLICT(account, hour) DO UPDATE SET charged = charged + excluded.charged, free = free + excluded.free
                """, [.text(account), .int(hour), .int(charged ? 1 : 0), .int(charged ? 0 : 1)])
            if let remaining {
                try run("INSERT OR REPLACE INTO budget(account, lim, remaining, reset_at, updated_at) VALUES(?, ?, ?, ?, ?)",
                        [.text(account), limit.map { .int(Int64($0)) } ?? .null, .int(Int64(remaining)),
                         reset.map { .real($0.timeIntervalSince1970) } ?? .null, .real(date.timeIntervalSince1970)])
            }
            try run("DELETE FROM calls WHERE hour < ?", [.int(hour - 48)])
        }
    }

    func budget(account: String, at date: Date = Date()) -> ProviderBudget {
        var budget = ProviderBudget(callsThisHour: 0, freeThisHour: 0)
        try? run("SELECT lim, remaining, reset_at FROM budget WHERE account = ?", [.text(account)]) { row in
            if sqlite3_column_type(row, 0) != SQLITE_NULL { budget.limit = Int(sqlite3_column_int64(row, 0)) }
            budget.remaining = Int(sqlite3_column_int64(row, 1))
            if sqlite3_column_type(row, 2) != SQLITE_NULL { budget.resetAt = Date(timeIntervalSince1970: sqlite3_column_double(row, 2)) }
        }
        let hour = Int64(date.timeIntervalSince1970 / 3_600)
        try? run("SELECT charged, free FROM calls WHERE account = ? AND hour = ?", [.text(account), .int(hour)]) { row in
            budget.callsThisHour = Int(sqlite3_column_int64(row, 0))
            budget.freeThisHour = Int(sqlite3_column_int64(row, 1))
        }
        return budget
    }
}

import Foundation
import GitKittieKit

// What changed since you last looked. Two levels:
//
// - Per card, exact: a card is *unseen* when its `updated_at` is newer than the last time
//   you opened it on this device, marked it read (`read_at`, in the repo), or first opened
//   its board. Kept on the device, so opening a card never commits anything.
// - Per board on the home screen, cheap: how many card files are new or sit in a different
//   lane than when you last opened the board, from directory listings alone.

/// How cards are ordered inside a lane or stage.
public struct CardSort: Hashable, Identifiable, Sendable {
    public enum Direction: String, Sendable { case ascending, descending }
    public enum Mode: String, Sendable { case board, created, oldest, updated, due, priority, unseenFirst, metadata }

    public let mode: Mode
    public let field: String?
    public let direction: Direction

    private init(mode: Mode, field: String? = nil, direction: Direction = .ascending) {
        self.mode = mode
        self.field = field
        self.direction = direction
    }

    public init?(rawValue: String) {
        if let mode = Mode(rawValue: rawValue), mode != .metadata {
            self.init(mode: mode, direction: mode == .created || mode == .updated ? .descending : .ascending)
            return
        }
        let parts = rawValue.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == "metadata", let direction = Direction(rawValue: parts[1]),
              let data = Data(base64Encoded: parts[2]), let field = String(data: data, encoding: .utf8), !field.isEmpty else { return nil }
        self.init(mode: .metadata, field: field, direction: direction)
    }

    public var rawValue: String {
        guard mode == .metadata, let field else { return mode.rawValue }
        return "metadata:\(direction.rawValue):\(Data(field.utf8).base64EncodedString())"
    }
    public var id: String { rawValue }

    public static let board = CardSort(mode: .board)
    public static let created = CardSort(mode: .created, direction: .descending)
    public static let oldest = CardSort(mode: .oldest)
    public static let updated = CardSort(mode: .updated, direction: .descending)
    public static let due = CardSort(mode: .due)
    public static let priority = CardSort(mode: .priority)
    public static let unseenFirst = CardSort(mode: .unseenFirst, direction: .descending)
    public static func metadata(_ field: String, direction: Direction) -> CardSort {
        CardSort(mode: .metadata, field: field, direction: direction)
    }
    public static let allCases = [board, created, oldest, updated, due, priority, unseenFirst]

    public var title: String {
        switch mode {
        case .board: return "Board Order"
        case .created: return "Newest First"
        case .oldest: return "Oldest First"
        case .updated: return "Last Updated"
        case .due: return "Due Date"
        case .priority: return "Priority"
        case .unseenFirst: return "Unseen First"
        case .metadata:
            guard let field else { return "Metadata" }
            return "\(field) (\(direction.rawValue))"
        }
    }
}

/// A board on the home screen, from its directory listing.
public struct BoardSummary: Codable, Sendable, Equatable {
    public var total: Int
    /// Cards that are new or changed lane since the board was last opened.
    public var changed: Int
    /// Cards per lane, for lanes that are neither backlog nor terminal (the live work).
    public var active: [LaneCount]

    public struct LaneCount: Codable, Sendable, Equatable, Identifiable {
        public var name: String
        public var count: Int
        public var id: String { name }
    }
}

extension AppModel {
    private var seenCardsKey: String { "gitkanban.seenCards" }
    private var seenBaselinesKey: String { "gitkanban.seenBaselines" }
    private var boardSnapshotsKey: String { "gitkanban.boardSnapshots" }
    private var boardSummariesKey: String { "gitkanban.boardSummaries" }

    static func cardSortDefaultsKey(_ boardKey: String) -> String {
        "gitkanban.cardSort.board.\(Data(boardKey.utf8).base64EncodedString())"
    }

    private struct CachedBoardSummary: Codable {
        var summary: BoardSummary
        var refreshedAt: Date
    }

    /// The storage key of the open board.
    var openBoardKey: String? {
        if isDemo { return "demo" }
        guard let repo = activeRepo, let folder = activeBoardFolder else { return nil }
        return "\(repo.id)|\(folder)"
    }

    func loadSeenState() {
        if let raw = defaults.string(forKey: "gitkanban.cardSort"), let sort = CardSort(rawValue: raw) { cardSort = sort }
        seenCards = Self.decodeDates(defaults.data(forKey: seenCardsKey))
        seenUpdateIDs = Set(defaults.stringArray(forKey: Self.seenUpdatesKey) ?? [])
        seenBaselines = Self.decodeDates(defaults.data(forKey: seenBaselinesKey))
        if let data = defaults.data(forKey: boardSnapshotsKey),
           let saved = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            boardSnapshots = saved
        }
        if let data = defaults.data(forKey: boardSummariesKey),
           let saved = try? JSONDecoder().decode([String: CachedBoardSummary].self, from: data) {
            boardSummaries = saved.mapValues(\.summary)
            boardSummaryLoadedAt = saved.mapValues(\.refreshedAt)
        }
    }

    private static func decodeDates(_ data: Data?) -> [String: Date] {
        guard let data, let raw = try? JSONDecoder().decode([String: TimeInterval].self, from: data) else { return [:] }
        return raw.mapValues(Date.init(timeIntervalSince1970:))
    }

    private func persist(_ dates: [String: Date], key: String) {
        if let data = try? JSONEncoder().encode(dates.mapValues(\.timeIntervalSince1970)) { defaults.set(data, forKey: key) }
    }

    private func persistSnapshots() {
        if let data = try? JSONEncoder().encode(boardSnapshots) { defaults.set(data, forKey: boardSnapshotsKey) }
    }

    private func persistBoardSummaries() {
        var saved: [String: CachedBoardSummary] = [:]
        for (key, summary) in boardSummaries {
            saved[key] = CachedBoardSummary(summary: summary, refreshedAt: boardSummaryLoadedAt[key] ?? Date())
        }
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: boardSummariesKey) }
    }

    // MARK: Cards

    /// Whether a card was updated since you last looked at it.
    public func isUnseen(_ card: Card) -> Bool {
        guard let key = openBoardKey, let updated = BoardProgress.date(card.fields.updatedAt) else { return false }
        let seen = [seenBaselines[key], seenCards["\(key)|\(card.fields.id)"], BoardProgress.date(card.fields.readAt)]
            .compactMap { $0 }.max()
        guard let seen else { return true }
        return updated > seen
    }

    public var unseenCount: Int { allCards.filter(isUnseen).count }

    /// Standard sorts plus each available scalar metadata field in both directions.
    public var cardSortOptions: [CardSort] {
        let fields = Set(allCards.flatMap { $0.fields.metadata.keys }).sorted()
        return CardSort.allCases + fields.flatMap { [CardSort.metadata($0, direction: .ascending), CardSort.metadata($0, direction: .descending)] }
    }

    /// Record that the card was looked at now (on this device only).
    public func markSeen(_ card: Card) {
        guard let key = openBoardKey, !card.fields.id.isEmpty else { return }
        seenCards["\(key)|\(card.fields.id)"] = Date()
        persist(seenCards, key: seenCardsKey)
    }

    /// Everything on the open board counts as seen from now.
    public func markAllSeen() {
        guard let key = openBoardKey else { return }
        seenBaselines[key] = Date()
        seenCards = seenCards.filter { !$0.key.hasPrefix("\(key)|") }
        persist(seenBaselines, key: seenBaselinesKey)
        persist(seenCards, key: seenCardsKey)
    }

    /// Cards in the chosen order. `.board` keeps the order they came in.
    public func sorted(_ cards: [Card]) -> [Card] {
        func updated(_ card: Card) -> Date { BoardProgress.date(card.fields.updatedAt) ?? .distantPast }
        switch cardSort.mode {
        case .board:
            return cards
        case .updated:
            return cards.sorted { updated($0) > updated($1) }
        case .unseenFirst:
            return cards.sorted { a, b in
                let ua = isUnseen(a), ub = isUnseen(b)
                return ua != ub ? ua : updated(a) > updated(b)
            }
        case .created, .oldest:
            // By `created_at`. Tasks without one go last, in their board order.
            let newestFirst = cardSort.mode == .created
            return Self.stableSorted(cards) { a, b in
                switch (BoardProgress.date(a.fields.createdAt), BoardProgress.date(b.fields.createdAt)) {
                case let (x?, y?): return x == y ? nil : (newestFirst ? x > y : x < y)
                case (.some, .none): return true
                case (.none, .some): return false
                case (.none, .none): return nil
                }
            }
        case .due:
            // Soonest due first (overdue on top). Tasks without a due date go last.
            return Self.stableSorted(cards) { a, b in
                switch (a.fields.due, b.fields.due) {
                case let (x?, y?): return x == y ? nil : x < y   // yyyy-MM-dd sorts as text
                case (.some, .none): return true
                case (.none, .some): return false
                case (.none, .none): return nil
                }
            }
        case .priority:
            let order = board?.config.priorities.map(\.id) ?? []
            func rank(_ card: Card) -> Int {
                card.fields.priority.flatMap { order.firstIndex(of: $0) } ?? Int.max
            }
            // Stable: equal priorities keep their board order.
            return cards.enumerated().sorted { a, b in
                let ra = rank(a.element), rb = rank(b.element)
                return ra != rb ? ra < rb : a.offset < b.offset
            }.map(\.element)
        case .metadata:
            guard let key = cardSort.field else { return cards }
            let values = cards.map { $0.fields.metadata[key] }
            let allNumeric = values.compactMap { $0 }.allSatisfy { value in
                switch value {
                case .number: true
                case .string(let text): Double(text) != nil
                default: false
                }
            }
            func compare(_ lhs: CardMetadataValue, _ rhs: CardMetadataValue) -> ComparisonResult {
                let result: ComparisonResult
                if allNumeric,
                   let a = numericValue(lhs), let b = numericValue(rhs) {
                    result = a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
                } else if let a = dateValue(lhs), let b = dateValue(rhs) {
                    result = a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
                } else {
                    switch (lhs, rhs) {
                    case let (.boolean(a), .boolean(b)):
                        result = a == b ? .orderedSame : (a ? .orderedDescending : .orderedAscending)
                    case let (.string(a), .string(b)):
                        result = a.localizedStandardCompare(b)
                    default:
                        result = String(describing: lhs).localizedStandardCompare(String(describing: rhs))
                    }
                }
                return cardSort.direction == .ascending ? result : (result == .orderedAscending ? .orderedDescending : result == .orderedDescending ? .orderedAscending : .orderedSame)
            }
            return cards.enumerated().sorted { a, b in
                let lhs = a.element.fields.metadata[key], rhs = b.element.fields.metadata[key]
                switch (lhs, rhs) {
                case (.some, .none): return true
                case (.none, .some): return false
                case let (.some(x), .some(y)):
                    let result = compare(x, y)
                    return result == .orderedSame ? a.offset < b.offset : result == .orderedAscending
                case (.none, .none): return a.offset < b.offset
                }
            }.map(\.element)
        }
    }

    private func numericValue(_ value: CardMetadataValue) -> Double? {
        switch value {
        case .number(let number): return number
        case .string(let string): return Double(string)
        default: return nil
        }
    }

    private func dateValue(_ value: CardMetadataValue) -> Date? {
        switch value {
        case .date(let date): return date
        case .string(let string): return BoardProgress.date(string)
        default: return nil
        }
    }

    /// `cards` ordered by `before`, which says whether the first goes before the second, or
    /// nil when they are equal: equal cards keep the order they came in.
    static func stableSorted(_ cards: [Card], by before: (Card, Card) -> Bool?) -> [Card] {
        cards.enumerated().sorted { a, b in before(a.element, b.element) ?? (a.offset < b.offset) }.map(\.element)
    }

    // MARK: Boards

    public func boardSummary(_ repo: AddedRepo, _ folder: String) -> BoardSummary? {
        boardSummaries["\(repo.id)|\(folder)"]
    }

    /// Summarize a board from its listing. The first time a board is ever summarized its
    /// current state becomes the reference, so nothing shows as changed until it does.
    public func loadBoardSummary(_ repo: AddedRepo, _ folder: String, force: Bool) async {
        guard rateLimitResetAt.map({ $0 <= Date() }) ?? true else { return }
        let key = "\(repo.id)|\(folder)"
        guard !boardSummaryRefreshes.contains(key) else { return }
        if !force, boardSummaries[key] != nil,
           Date().timeIntervalSince(boardSummaryLoadedAt[key] ?? .distantPast) < 300 { return }
        guard let source = source(for: repo) else { return }
        boardSummaryRefreshes.insert(key)
        if boardSummaries[key] == nil { loadingBoardSummaries.insert(key) }
        defer {
            boardSummaryRefreshes.remove(key)
            loadingBoardSummaries.remove(key)
        }
        let listing: BoardListing
        do { listing = try await RemoteBoardStore.listing(source: source, folder: folder) }
        catch { recordRateLimit(error); return }
        if boardSnapshots[key] == nil {
            boardSnapshots[key] = listing.locations
            persistSnapshots()
        }
        boardSummaries[key] = Self.summary(listing, since: boardSnapshots[key] ?? [:])
        boardSummaryLoadedAt[key] = Date()
        persistBoardSummaries()
        if listing.readAppearance {
            rememberAppearance(name: listing.name, icon: listing.icon, color: listing.color, repoID: repo.id, folder: folder)
        }
    }

    /// Load from disk first, then refresh stale cached stats without holding up the home list.
    public func loadBoardCount(_ repo: AddedRepo, _ folder: String) async {
        let key = "\(repo.id)|\(folder)"
        if boardSummaries[key] == nil {
            await loadBoardSummary(repo, folder, force: false)
        } else if Date().timeIntervalSince(boardSummaryLoadedAt[key] ?? .distantPast) >= 300 {
            Task { await loadBoardSummary(repo, folder, force: true) }
        }
    }

    /// Refresh every added board's summary (pull to refresh on the home screen).
    public func refreshBoardSummaries() async {
        guard rateLimitResetAt.map({ $0 <= Date() }) ?? true else { return }
        for repo in addedRepos {
            for board in repo.boards { await loadBoardSummary(repo, board.folder, force: true) }
        }
        await boardSummariesDidRefresh()
    }

    /// Opening a board is looking at it: its listing becomes the new reference, and the
    /// first open sets the baseline older updates are measured against.
    func boardWasOpened(_ repo: AddedRepo, folder: String) async {
        let key = "\(repo.id)|\(folder)"
        if seenBaselines[key] == nil {
            seenBaselines[key] = Date()
            persist(seenBaselines, key: seenBaselinesKey)
        }
        guard let source = source(for: repo),
              let listing = try? await RemoteBoardStore.listing(source: source, folder: folder) else { return }
        boardSnapshots[key] = listing.locations
        persistSnapshots()
        boardSummaries[key] = Self.summary(listing, since: listing.locations)
        boardSummaryLoadedAt[key] = Date()
        persistBoardSummaries()
        if listing.readAppearance {
            rememberAppearance(name: listing.name, icon: listing.icon, color: listing.color, repoID: repo.id, folder: folder)
        }
    }

    static func summary(_ listing: BoardListing, since snapshot: [String: String]) -> BoardSummary {
        let active = listing.lanes
            .filter { !$0.isBacklog && $0.terminal != true }
            .map { BoardSummary.LaneCount(name: $0.name, count: listing.count(in: $0)) }
            .filter { $0.count > 0 }
        return BoardSummary(total: listing.total, changed: listing.changes(since: snapshot), active: active)
    }
}

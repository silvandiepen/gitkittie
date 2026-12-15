import Foundation
import GitKittieKit

// The local store (`TaskStore.swift`) as the app uses it: the board at launch, search and
// history over every board read on this device, and the Storage line.

/// The Storage line in the activity list and storage settings.
public struct StorageStatus: Sendable, Equatable {
    public var bytes: Int64
    public var cards: Int
    public var lastSync: Date?
    public var pendingChanges: Int
    public var budget: ProviderBudget?

    /// "Local store 1.2 MB · 340 tasks · synced 10:42 · 2 changes waiting"
    public var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        var parts = ["Local store \(size)", "\(cards) tasks"]
        if let lastSync {
            parts.append("synced " + lastSync.formatted(date: Calendar.current.isDateInToday(lastSync) ? .omitted : .abbreviated, time: .shortened))
        }
        parts.append(pendingChanges == 0 ? "nothing waiting" : "\(pendingChanges) change\(pendingChanges == 1 ? "" : "s") waiting")
        return parts.joined(separator: " · ")
    }

    /// "Git host calls this hour: 42 (+120 unchanged, free) · 4,210 left"
    public var callsSummary: String? {
        guard let budget else { return nil }
        var text = "Git host calls this hour: \(budget.callsThisHour)"
        if budget.freeThisHour > 0 { text += " (+\(budget.freeThisHour) unchanged, free)" }
        if let remaining = budget.remaining { text += " · \(remaining.formatted()) left" }
        if budget.isLow, let reset = budget.resetAt, reset > Date() {
            text += budget.isExhausted
                ? " · limit low, background refresh resumes at \(reset.formatted(date: .omitted, time: .shortened))"
                : " · limit low, background refresh slowed until \(reset.formatted(date: .omitted, time: .shortened))"
        }
        return text
    }
}

extension AppModel {
    /// The board as the store last had it, overlaid with the changes still in the outbox.
    /// Nil when this board was never read on this device, or what is stored does not make
    /// a board. Nothing is asked of the host.
    func storedBoard(_ repo: AddedRepo, folder: String) async -> (workspace: Workspace, project: BoardProject, board: LoadedBoard)? {
        guard await readCache.listing(repo: repo.id, directory: folder) != nil else { return nil }
        let snapshot = OutboxSource(base: StoredSnapshotSource(cache: readCache, repoKey: repo.id), outbox: outbox, repoKey: repo.id,
                                    branch: repo.branch, persistsReads: false, cache: readCache, saved: {})
        guard let loaded = try? await RemoteBoardStore.loadBoard(source: snapshot, folder: folder, loadBacklog: false),
              !loaded.board.columns.isEmpty else { return nil }
        return (Workspace(rootConfig: loaded.rootConfig, projects: [loaded.project]), loaded.project, loaded.board)
    }

    /// Tasks on every board read on this device that match the words, best match first.
    public func searchStoredTasks(_ query: String, limit: Int = 50) async -> [StoredCard] {
        await readCache.store.search(query, limit: limit)
    }

    /// What changed on a task of the open board: on this device, and seen in git.
    public func history(of card: Card) async -> [CardHistoryEntry] {
        guard let repo = activeRepo else { return [] }
        return await readCache.store.history(repo: repo.id, cardID: card.fields.id.isEmpty ? card.id : card.fields.id)
    }

    /// Tasks on every board read on this device that are due up to `through`, soonest first.
    public func storedTasksDue(through day: Date) async -> [StoredCard] {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        // A due value with a time sorts after the bare day: include the whole day.
        return await readCache.store.cardsDue(through: formatter.string(from: day) + "T99")
    }

    /// The Storage line: the store's size, when a board was last read from the host, what
    /// waits to be sent, and the host's call budget.
    public func storageStatus() async -> StorageStatus {
        let diagnostics = await readCache.store.diagnostics()
        let pending = await outbox.operations().filter { $0.state != .failed }.count
        let budget = await connection?.httpClient?.budget()
        return StorageStatus(bytes: diagnostics.bytes, cards: diagnostics.cards, lastSync: diagnostics.lastSync,
                             pendingChanges: pending, budget: budget)
    }

    /// Whether a background refresh should be left out now to save the host's call budget
    /// (see `BackgroundCheckPolicy`). What the person does (opening a board, a change) is
    /// never held back by this.
    func shouldSkipBackgroundRefresh(now: Date = Date(), force: Bool = false) async -> Bool {
        let budget = await connection?.httpClient?.budget()
        return BackgroundCheckPolicy.shouldSkip(budget: budget, lastCheck: lastNewsCheckAt, now: now, force: force)
    }
}

/// When a round of background checks is left out. The host's call budget is one pool shared by
/// every device and tool on the account, so a round that is not needed costs the others.
enum BackgroundCheckPolicy {
    /// Two timers, or a timer and a push, asking within this time are one round.
    static let minimumSpacing: TimeInterval = 60
    /// The wait between rounds while the budget is low, or this device has used much of it.
    static let lowBudgetSpacing: TimeInterval = 15 * 60
    /// Charged calls this device may make in an hour before it slows down: a fifth of GitHub's
    /// 5,000, so five devices still fit.
    static let deviceHourlyCap = 1_000

    static func shouldSkip(budget: ProviderBudget?, lastCheck: Date?, now: Date, force: Bool) -> Bool {
        let sinceLast = lastCheck.map { now.timeIntervalSince($0) }
        // Not until it resets, even for a push.
        if budget?.isExhausted == true { return true }
        if !force, let sinceLast, sinceLast < minimumSpacing { return true }
        let slow = budget?.isLow == true || (budget?.callsThisHour ?? 0) >= deviceHourlyCap
        if slow, let sinceLast, sinceLast < lowBudgetSpacing { return true }
        return false
    }
}

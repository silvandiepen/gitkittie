import Foundation
import GitKittieKit

// Home, export, import and the daily backup (GKT-018), all from the local store: nothing here
// asks the host for anything except the writes an import queues.

/// What an import did.
public struct ImportResult: Equatable, Sendable {
    public var written = 0
    public var failed: [String] = []
    public var summary: String {
        failed.isEmpty ? "Imported \(written) task\(written == 1 ? "" : "s")."
            : "Imported \(written), \(failed.count) could not be written: \(failed.prefix(3).joined(separator: "; "))"
    }
}

/// A menu's ask to move boards in or out as JSON.
public enum BoardTransferRequest: Equatable, Sendable {
    case exportOpenBoard, exportAll, importFile
}

extension AppModel {

    // MARK: Home

    /// The handles that are you, for putting your tasks first: the signed-in login and the
    /// name you are known by on the open board.
    public var myHandles: [String] {
        var handles: [String] = []
        if let login = connection?.login { handles.append(login) }
        let id = reviewerID
        if !id.isEmpty, !handles.contains(where: { $0.lowercased() == id.lowercased() }) { handles.append(id) }
        return handles
    }

    /// What Home shows, built from the store.
    public func homeSections(now: Date = Date(), calendar: Calendar = .current) async -> HomeSections {
        let since = Review.timestamp(calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now)) ?? now)
        let cards = await readCache.store.homeCandidates(updatedSince: since)
        return HomeBucketing.sections(cards, now: now, calendar: calendar, handles: myHandles)
    }

    /// The board a stored card is on and the card itself, found again in the sidebar.
    public func boardOf(_ card: StoredCard) -> (repo: AddedRepo, board: SelectedBoard)? {
        guard let repo = addedRepos.first(where: { $0.id == card.repo }),
              let board = repo.boards.first(where: { $0.folder == card.board }) else { return nil }
        return (repo, board)
    }

    /// Open a task from Home on its board, with the task selected.
    public func openStoredCard(_ card: StoredCard) async {
        guard let (repo, board) = boardOf(card) else { return }
        await showBoard(repo, board)
        if let found = allCards.first(where: { $0.id == card.id }) { selectedCard = found }
    }

    /// The name of the board of a stored card.
    public func boardName(of card: StoredCard) -> String { boardOf(card)?.board.name ?? card.board }

    // MARK: Search from the store

    /// ⌘K's search over the store's full-text index, as the bar's provider. The store is
    /// asked here, ahead of the provider being used, because a provider answers at once.
    public func storeSearchProvider(_ query: String, limit: Int = 30) async -> CommandSearchProvider? {
        let found = await searchStoredTasks(query, limit: limit)
        guard await readCache.store.diagnostics().cards > 0 else { return nil }
        var hits = found.map { stored in
            CommandSearchHit(card: SearchableCard(cardID: stored.id, title: stored.title,
                                                  laneName: Self.laneLabel(stored.lane), boardName: boardName(of: stored),
                                                  boardKey: "\(stored.repo)|\(stored.board)"), score: 0)
        }
        // The index matches whole words (the last as a prefix); the in-memory matcher also
        // finds the middle of a word in the boards that are loaded. Both, the index first.
        let known = Set(hits.map(\.id))
        hits += InMemoryCommandSearch(cards: searchableCards()).search(query, limit: limit).filter { !known.contains($0.id) }
        return StoredCommandSearch(hits: hits)
    }

    static func laneLabel(_ folder: String) -> String { CardHistoryTimeline.laneName(folder, []) }

    // MARK: Export

    private func snapshotSource(_ repo: AddedRepo) -> OutboxSource {
        OutboxSource(base: StoredSnapshotSource(cache: readCache, repoKey: repo.id), outbox: outbox, repoKey: repo.id,
                     branch: repo.branch, persistsReads: false, cache: readCache, saved: {})
    }

    /// One board as the store has it, with the changes still waiting in the outbox.
    public func exportedBoard(_ repo: AddedRepo, _ board: SelectedBoard) async -> ExportedBoard {
        let stored = await readCache.store.cards(repo: repo.id, board: board.folder)
        let snapshot = snapshotSource(repo)
        var cards: [ExportedCard] = []
        for card in stored {
            guard let text = try? await snapshot.readText(card.path) else { continue }
            let file = card.path.split(separator: "/").last.map(String.init) ?? card.path
            cards.append(ExportedCard(id: card.id, title: card.title, status: card.status ?? "", lane: card.lane, file: file,
                                      due: card.due, assignee: card.assignee, text: text))
        }
        return ExportedBoard(repo: repo.id, folder: board.folder, name: board.name, cards: cards)
    }

    public func exportFile(boards: [(AddedRepo, SelectedBoard)]) async -> BoardExportFile {
        var result: [ExportedBoard] = []
        for (repo, board) in boards { result.append(await exportedBoard(repo, board)) }
        return BoardExportFile(boards: result)
    }

    /// The open board, or nil when none is open.
    public func exportOpenBoard() async -> BoardExportFile? {
        guard let repo = activeRepo, let folder = activeBoardFolder, let board = repo.boards.first(where: { $0.folder == folder }) else { return nil }
        return await exportFile(boards: [(repo, board)])
    }

    public func exportAllBoards() async -> BoardExportFile {
        await exportFile(boards: addedRepos.flatMap { repo in repo.boards.map { (repo, $0) } })
    }

    /// A good file name for an export.
    public func exportFileName(all: Bool) -> String {
        let day = CardDates.day(Date())
        let name = all ? "Tasks" : (addedRepos.first { $0.id == activeRepo?.id }?.boards.first { $0.folder == activeBoardFolder }?.name ?? "Board")
        return "\(name) \(day).json".replacingOccurrences(of: "/", with: "-")
    }

    // MARK: Import

    private func importTarget(_ repo: AddedRepo, _ board: SelectedBoard, loaded: LoadedBoard?, texts: Set<String>) async -> ImportTarget {
        let stored = await readCache.store.cards(repo: repo.id, board: board.folder)
        let snapshot = snapshotSource(repo)
        var existing: [String: ImportTarget.Existing] = [:]
        for card in stored where texts.contains(card.id) {
            if let text = try? await snapshot.readText(card.path) { existing[card.id] = .init(path: card.path, text: text) }
        }
        let lanes = loaded?.config.lanes ?? []
        return ImportTarget(repo: repo.id, folder: board.folder, lanes: lanes, existing: existing, usedPaths: Set(stored.map(\.path)))
    }

    /// What importing `file` would do on the added boards. Nothing is written.
    public func importPlan(for file: BoardExportFile) async -> ImportPlan {
        var targets: [ImportTarget] = []
        var fallback: ImportTarget?
        for repo in addedRepos {
            for board in repo.boards {
                let wanted = Set(file.boards.flatMap { $0.cards.map(\.id) })
                let isOpen = repo.id == activeRepo?.id && board.folder == activeBoardFolder
                let loaded = isOpen ? self.board : (await storedBoard(repo, folder: board.folder))?.board
                let target = await importTarget(repo, board, loaded: loaded, texts: wanted)
                if file.boards.contains(where: { $0.repo == repo.id && $0.folder == board.folder }) { targets.append(target) }
                if isOpen { fallback = target }
            }
        }
        return BoardImportPlanner.plan(file, targets: targets, fallback: fallback)
    }

    /// Write what the plan says through the normal write path (the outbox, which sends
    /// them in batched commits). A task that exists and differs is only written with `replacing`.
    public func performImport(_ plan: ImportPlan, replacing: Bool) async -> ImportResult {
        var result = ImportResult()
        for item in plan.toWrite(replacing: replacing) {
            guard let repo = addedRepos.first(where: { $0.id == item.targetRepo }), let source = source(for: repo),
                  let path = BoardImportPlanner.path(of: item) else { result.failed.append(item.card.id); continue }
            do {
                try await source.write(path: path, text: item.card.text, message: "Import task \(item.card.id)")
                result.written += 1
            } catch {
                result.failed.append("\(item.card.id): \(error.localizedDescription)")
            }
        }
        await refreshSyncItems()
        if let repo = activeRepo, let folder = activeBoardFolder, plan.items.contains(where: { $0.targetRepo == repo.id && $0.targetFolder == folder }) {
            await openBoard(repo, folder: folder)
        }
        return result
    }

    // MARK: Daily backup

    /// Today's backup of every board, once a day, kept 14 days. Called when the app has
    /// restored; it does not run on a timer.
    public func runDailyBackupIfNeeded(now: Date = Date()) async {
        guard BoardBackup.isDue(in: backupDirectory, now: now), !addedRepos.isEmpty else { return }
        let file = await exportAllBoards()
        // A day with nothing read yet must not push out a real backup.
        guard file.cardCount > 0 else { return }
        try? BoardBackup.write(file, to: backupDirectory, now: now)
    }

    /// The backups kept, newest first.
    public var backups: [URL] { BoardBackup.existing(in: backupDirectory) }
}

/// Search hits the store's index already found, as a command-bar provider.
public struct StoredCommandSearch: CommandSearchProvider {
    public var hits: [CommandSearchHit]
    public init(hits: [CommandSearchHit]) { self.hits = hits }
    public func search(_ query: String, limit: Int) -> [CommandSearchHit] { Array(hits.prefix(limit)) }
}

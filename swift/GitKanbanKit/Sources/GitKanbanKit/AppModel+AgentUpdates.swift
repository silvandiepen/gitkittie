import Foundation
import GitKittieKit

struct UpdateSourceDay {
    let repo: AddedRepo
    let board: SelectedBoard
    let directory: BoardFileEntry

    var boardID: String { "\(repo.id)|\(board.folder)" }
    var id: String { "\(boardID)|\(directory.path)" }
}

extension AppModel {
    static let seenUpdatesKey = "gitkanban.seenUpdates"

    public var unseenUpdateCount: Int { agentUpdates.count(where: isUpdateUnseen) }

    public func isUpdateUnseen(_ item: BoardAgentUpdate) -> Bool {
        !seenUpdateIDs.contains(item.id)
    }

    /// Updates are immutable. Store one local mark per file so identical posts stay independent.
    public func setUpdatesSeen(_ seen: Bool, ids: Set<BoardAgentUpdate.ID>) {
        let next = seen ? seenUpdateIDs.union(ids) : seenUpdateIDs.subtracting(ids)
        guard next != seenUpdateIDs else { return }
        seenUpdateIDs = next
        defaults.set(next.sorted(), forKey: Self.seenUpdatesKey)
    }

    public var hasOlderAgentUpdates: Bool { !pendingUpdateDays.isEmpty }

    public func loadAgentUpdates() async {
        guard !isLoadingAgentUpdates, !isLoadingOlderAgentUpdates else { return }
        isLoadingAgentUpdates = true
        defer { isLoadingAgentUpdates = false }
        await ProviderAccess.$feature.withValue(.updates) {
            var directories: [UpdateSourceDay] = []
            var availableBoardIDs: Set<String> = []
            var indexedBoardIDs: Set<String> = []
            var failed = false
            for repo in addedRepos {
                for board in repo.boards {
                    let boardID = "\(repo.id)|\(board.folder)"
                    availableBoardIDs.insert(boardID)
                    guard let source = updateSource(for: repo) else { failed = true; continue }
                    do {
                        let days = try await AgentBoard(source: source, folder: board.folder).listUpdateDays()
                        directories += days.map { UpdateSourceDay(repo: repo, board: board, directory: $0) }
                        indexedBoardIDs.insert(boardID)
                    } catch {
                        recordRateLimit(error)
                        failed = true
                    }
                }
            }
            guard !Task.isCancelled else { return }
            let recent = recentUpdateDays(in: directories)
            let succeeded = await loadUpdateDays(recent)
            guard !Task.isCancelled else { return }
            let retained = pendingUpdateDays.filter {
                availableBoardIDs.contains($0.boardID) && !indexedBoardIDs.contains($0.boardID)
            }
            let indexedDayIDs = Set(directories.map(\.id))
            let retainedRows = agentUpdates.filter { item in
                guard availableBoardIDs.contains(item.boardID) else { return false }
                let path = String(item.path.split(separator: "/").dropLast().joined(separator: "/"))
                let dayID = "\(item.boardID)|\(path)"
                // Keep items posted while the directory scan was in progress.
                return !indexedBoardIDs.contains(item.boardID) || indexedDayIDs.contains(dayID)
                    || !loadedUpdateDayIDs.contains(dayID)
            }
            agentUpdates = retainedRows
            let knownDays = indexedDayIDs.union(retained.map(\.id))
            loadedUpdateDayIDs.formIntersection(knownDays)
            pendingUpdateDays = (directories + retained).filter { !loadedUpdateDayIDs.contains($0.id) }
            agentUpdatesRefreshWarning = failed || succeeded.count < recent.count
                ? "Couldn’t refresh every board. Showing the last loaded updates where available." : nil
        }
    }

    public func loadOlderAgentUpdates() async {
        guard !isLoadingAgentUpdates, !isLoadingOlderAgentUpdates, hasOlderAgentUpdates else { return }
        isLoadingOlderAgentUpdates = true
        defer { isLoadingOlderAgentUpdates = false }
        await ProviderAccess.$feature.withValue(.updates) {
            let page = recentUpdateDays(in: pendingUpdateDays)
            let succeeded = await loadUpdateDays(page)
            pendingUpdateDays.removeAll { succeeded.contains($0.id) }
            if !Task.isCancelled && succeeded.count < page.count {
                agentUpdatesRefreshWarning = "Couldn’t load every older update. Try again when sync is available."
            } else if agentUpdatesRefreshWarning == "Couldn’t load every older update. Try again when sync is available." {
                agentUpdatesRefreshWarning = nil
            }
        }
    }

    /// Three active dates at a time. Root listings give us dates without reading their entries.
    private func recentUpdateDays(in days: [UpdateSourceDay]) -> [UpdateSourceDay] {
        let dates = Set(Set(days.map(\.directory.name)).sorted(by: >).prefix(3))
        return days.filter { dates.contains($0.directory.name) }
    }

    private func updateSource(for repo: AddedRepo) -> (any BoardWritable)? {
        if !repo.kind.isFolder, rateLimitResetAt.map({ $0 > .now }) == true { return nil }
        return source(for: repo)
    }

    private func loadUpdateDays(_ days: [UpdateSourceDay]) async -> Set<String> {
        var succeeded: Set<String> = []
        var loaded: [BoardAgentUpdate] = []
        for day in days {
            if Task.isCancelled { break }
            guard let source = updateSource(for: day.repo) else { continue }
            do {
                let board = AgentBoard(source: source, folder: day.board.folder)
                let entries = try await board.listUpdateEntries(in: day.directory)
                loaded += entries.map {
                    BoardAgentUpdate(boardID: day.boardID, boardName: day.board.name, update: $0.update, path: $0.path)
                }
                succeeded.insert(day.id)
            } catch {
                recordRateLimit(error)
            }
        }
        var rows: [String: BoardAgentUpdate] = [:]
        for item in agentUpdates + loaded { rows[item.id] = item }
        agentUpdates = rows.values.sorted { ($0.update.timestamp, $0.id) > ($1.update.timestamp, $1.id) }
        loadedUpdateDayIDs.formUnion(succeeded)
        return succeeded
    }

    /// Progress is fetched when expanded. Opening the inbox only needs the update directories.
    public func loadAgentUpdateProgress() async {
        guard !isLoadingUpdateProgress else { return }
        isLoadingUpdateProgress = true
        defer { isLoadingUpdateProgress = false }
        await ProviderAccess.$feature.withValue(.updates) {
            var summaries = Dictionary(uniqueKeysWithValues: boardProgress.map { ($0.boardID, $0) })
            let updatesByBoard = Dictionary(grouping: agentUpdates, by: \.boardID)
            var boardIDs: Set<String> = []
            var failed = false
            for repo in addedRepos {
                for board in repo.boards {
                    let id = "\(repo.id)|\(board.folder)"
                    boardIDs.insert(id)
                    guard let source = updateSource(for: repo) else { failed = true; continue }
                    do {
                        let shell = try await AgentBoard(source: source, folder: board.folder).shell()
                        let counts = shell.listing.lanes.reduce(into: [String: Int]()) {
                            $0[$1.name, default: 0] += shell.listing.count(in: $1)
                        }
                        let activeFiles = shell.listing.lanes.filter { $0.status == "in-progress" }
                            .flatMap { shell.listing.files[$0.id] ?? [] }
                        var latest: [String: AgentUpdate] = [:]
                        for item in updatesByBoard[id] ?? [] {
                            let update = item.update
                            guard let card = update.cardID, latest[card] == nil,
                                  activeFiles.contains(where: { $0 == card + ".md" || $0.hasPrefix(card + "-") })
                            else { continue }
                            latest[card] = update
                        }
                        summaries[id] = BoardProgressSummary(boardID: id, boardName: board.name, lanes: counts, latestByCard: latest)
                    } catch {
                        recordRateLimit(error)
                        failed = true
                    }
                }
            }
            guard !Task.isCancelled else { return }
            boardProgress = summaries.values.filter { boardIDs.contains($0.boardID) }.sorted { $0.boardName < $1.boardName }
            updateProgressWarning = failed ? "Couldn’t load progress for every board." : nil
        }
    }

    public func openTask(from update: BoardAgentUpdate) async -> Bool {
        guard let cardID = update.update.cardID else { return false }
        for repo in addedRepos {
            guard let board = repo.boards.first(where: { "\(repo.id)|\($0.folder)" == update.boardID }) else { continue }
            if activeRepo?.id != repo.id || activeBoardFolder != board.folder {
                await openBoard(repo, folder: board.folder)
            }
            guard activeRepo?.id == repo.id, activeBoardFolder == board.folder else { return false }
            if card(withID: cardID) == nil {
                for lane in self.board?.config.lanes.filter(\.isBacklog) ?? [] {
                    await loadBacklogLane(lane)
                    if card(withID: cardID) != nil { break }
                }
            }
            guard let card = card(withID: cardID) else { return false }
            isShowingAgentUpdates = false
            selectedCard = card
            return true
        }
        return false
    }

    public func updateImage(_ path: String, for item: BoardAgentUpdate) async throws -> Data {
        guard AgentUpdateFormat.isImagePath(path), item.update.images?.contains(path) == true else {
            throw AgentBoardError("This image is unavailable.")
        }
        for repo in addedRepos {
            guard let board = repo.boards.first(where: { "\(repo.id)|\($0.folder)" == item.boardID }),
                  let source = source(for: repo) else { continue }
            let fullPath = board.folder.isEmpty ? path : "\(board.folder)/\(path)"
            return try await source.readData(fullPath)
        }
        throw AgentBoardError("The board for this image is unavailable.")
    }
}

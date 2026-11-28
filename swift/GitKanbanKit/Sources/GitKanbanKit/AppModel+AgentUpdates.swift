import Foundation

extension AppModel {
    /// Refresh the update feed and per-board lane/card overview from the synced board files.
    public func loadAgentUpdates() async {
        guard !isLoadingAgentUpdates else { return }
        isLoadingAgentUpdates = true
        defer { isLoadingAgentUpdates = false }
        var feed: [BoardAgentUpdate] = []
        var summaries: [BoardProgressSummary] = []
        for repo in addedRepos {
            guard let source = source(for: repo) else { continue }
            for board in repo.boards {
                let agentBoard = AgentBoard(source: source, folder: board.folder)
                guard let updates = try? await agentBoard.listUpdates(), let shell = try? await agentBoard.shell() else { continue }
                feed += updates.map { BoardAgentUpdate(boardID: "\(repo.id)|\(board.folder)", boardName: board.name, update: $0) }
                let cards = (try? await agentBoard.listCards(limit: 10_000)) ?? []
                var counts: [String: Int] = [:]
                for card in cards { if let lane = card["lane"] as? String { counts[lane, default: 0] += 1 } }
                let activeStatuses = Set(shell.config.lanes.filter { $0.status == "in-progress" }.map(\.name))
                let activeCards = Set(cards.filter { activeStatuses.contains($0["lane"] as? String ?? "") }.compactMap { $0["id"] as? String })
                let latest = Dictionary(grouping: updates.filter { $0.cardID.map(activeCards.contains) == true }, by: { $0.cardID! })
                    .compactMapValues { AgentUpdateFormat.ordered($0).first }
                summaries.append(BoardProgressSummary(boardID: "\(repo.id)|\(board.folder)", boardName: board.name, lanes: counts, latestByCard: latest))
            }
        }
        agentUpdates = feed.sorted { $0.update.timestamp > $1.update.timestamp }
        boardProgress = summaries.sorted { $0.boardName.localizedCaseInsensitiveCompare($1.boardName) == .orderedAscending }
    }
}

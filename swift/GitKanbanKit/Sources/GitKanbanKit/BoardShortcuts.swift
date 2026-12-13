import Foundation
import GitKittieKit

// Keyboard moves (GKT-017): ⌘] / ⌘[ move the selected card one lane along, ⌘↩ sends it to the
// board's done lane, ⌃1–⌃9 open favourite / added board N, ⌘0 shows All Tasks.

extension LaneSwipe {
    /// The lane a "done" shortcut sends a card to: the pipeline lane whose status is `done`,
    /// else the first terminal lane (a board whose end lane is "Shipped" or "Won"). Backlog and
    /// uncategorised lanes never count. `nil` when the board has no end lane.
    public static func doneLane(in lanes: [Lane]) -> Lane? {
        let pipeline = lanes.filter { !$0.folder.isEmpty && !$0.isBacklog }
        return pipeline.first { $0.status == "done" } ?? pipeline.first { $0.terminal == true }
    }
}

extension AppModel {
    /// The lane ⌘↩ sends `card` to; `nil` when it is there already or the board has none.
    public func doneTarget(of card: Card) -> Lane? {
        guard let lane = LaneSwipe.doneLane(in: board?.config.lanes ?? []),
              location(ofCard: card)?.id != lane.id else { return nil }
        return lane
    }

    /// ⌘] / ⌘[ on the selected card. Returns the lane it moved to.
    @discardableResult
    public func moveSelectedCard(_ direction: LaneSwipe) async -> Lane? {
        guard let card = selectedCard, let lane = await swipe(card, direction) else { return nil }
        reselect(card.id)
        return lane
    }

    /// ⌘↩ on the selected card.
    @discardableResult
    public func moveSelectedCardToDone() async -> Lane? {
        guard let card = selectedCard, let lane = doneTarget(of: card) else { return nil }
        await moveCard(card, to: lane)
        reselect(card.id)
        return lane
    }

    /// Move the selected card to any lane (the command bar's "Move selected card to …").
    public func moveSelectedCard(to lane: Lane) async {
        guard let card = selectedCard else { return }
        await moveCard(card, to: lane)
        reselect(card.id)
    }

    private func reselect(_ id: String) {
        if let fresh = allCards.first(where: { $0.id == id }) { selectedCard = fresh }
    }

    /// Boards in shortcut order: favourites first (A to Z), then the other added boards in
    /// sidebar order. ⌃1 is the first.
    public var boardShortcutTargets: [(repo: AddedRepo, board: SelectedBoard)] {
        let favourites = favoriteBoards.map { ($0.repo, $0.board) }
        let others = addedRepos.flatMap { repo in repo.boards.filter { !$0.isFavorite }.map { (repo, $0) } }
        return favourites + others
    }

    /// ⌃1–⌃9. `number` counts from 1. Returns whether there was such a board.
    @discardableResult
    public func openBoardShortcut(_ number: Int) async -> Bool {
        let targets = boardShortcutTargets
        guard number >= 1, number <= targets.count else { return false }
        await showBoard(targets[number - 1].repo, targets[number - 1].board)
        return true
    }

    /// Show a board on its tasks, leaving whichever other screen was up.
    public func showBoard(_ repo: AddedRepo, _ board: SelectedBoard) async {
        showAllTasksOff()
        await openBoard(repo, folder: board.folder)
    }

    /// ⌘0: the screen across all boards (the next card turns it into a Home).
    public func showAllTasksHome() {
        isShowingAgentUpdates = false
        isShowingReviews = false
        isShowingDocs = false
        isShowingAllTasks = true
    }

    private func showAllTasksOff() {
        isShowingAllTasks = false
        isShowingAgentUpdates = false
        isShowingReviews = false
        isShowingDocs = false
    }

    /// The board ⌃←/⌃→ or a swipe changes to: the neighbour in shortcut order.
    public func neighbourBoard(_ direction: LaneSwipe) -> (repo: AddedRepo, board: SelectedBoard)? {
        let targets = boardShortcutTargets
        guard let current = targets.firstIndex(where: { $0.repo.id == activeRepo?.id && $0.board.folder == activeBoardFolder }) else {
            return direction == .forward ? targets.first : nil
        }
        let next = direction == .forward ? current + 1 : current - 1
        return targets.indices.contains(next) ? targets[next] : nil
    }
}

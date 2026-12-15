import Foundation
import GitKittieKit

/// Every task of every board read on this device, with what the filter engine needs to know about
/// the moment: built from the local store, so filtering is instant and works offline.
public struct TaskFilterSnapshot: Sendable {
    public var cards: [StoredCard]
    public var context: TaskFilterContext
    public init(cards: [StoredCard], context: TaskFilterContext) {
        self.cards = cards
        self.context = context
    }
    public func groups(_ filter: TaskFilter) -> [TaskGroup] { TaskFilterEngine.apply(cards, filter, context) }
}

extension AppModel {
    /// The tasks of the local store for filtering. `query` is run through the full-text index too, so
    /// a word in a task's text finds it, not only one in its title.
    public func taskFilterSnapshot(query: String = "", now: Date = Date(), calendar: Calendar = .current) async -> TaskFilterSnapshot {
        let cards = await readCache.store.allCards()
        var names: [String: String] = [:]
        for repo in addedRepos { for board in repo.boards { names["\(repo.id)|\(board.folder)"] = board.name } }
        var reviews: Set<String> = []
        for board in reviewInbox {
            for request in board.open { if let card = request.card { reviews.insert("\(board.repoID)|\(board.boardFolder)|\(card)") } }
        }
        var matched: Set<String>?
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            matched = Set(await readCache.store.search(query, limit: 1_000).map { TaskKey.card($0) })
        }
        return TaskFilterSnapshot(cards: cards, context: TaskFilterContext(now: now, calendar: calendar, handles: myHandles, boardNames: names,
                                                                           openReviews: reviews, textMatches: matched))
    }

    /// Tasks whose text matches `query` in the store's full-text index, by `TaskKey.card`; nil for an empty query.
    public func storedTextMatches(_ query: String) async -> Set<String>? {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return Set(await readCache.store.search(query, limit: 1_000).map { TaskKey.card($0) })
    }
}

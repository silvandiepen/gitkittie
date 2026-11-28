import GitKittieKit

/// Swiping a task across the lanes view (GITKITTIE-144): which lane it lands in.
public enum LaneSwipe: Sendable {
    /// Towards the end of the pipeline (To do → In Progress → …).
    case forward
    /// Back towards the start.
    case back

    /// The lane a task in `lane` moves to, or `nil` at either end. Only the real, ordered
    /// lanes count: the backlog lanes sit outside the pipeline, so a task in one can only
    /// swipe forward, into the first lane; nothing swipes into a backlog or uncategorised.
    public static func neighbour(of lane: Lane?, in lanes: [Lane], _ direction: LaneSwipe) -> Lane? {
        let pipeline = lanes.filter { !$0.folder.isEmpty && !$0.isBacklog }
        guard let lane, let index = pipeline.firstIndex(where: { $0.id == lane.id }) else {
            return direction == .forward ? pipeline.first : nil
        }
        let next = direction == .forward ? index + 1 : index - 1
        return pipeline.indices.contains(next) ? pipeline[next] : nil
    }
}

extension AppModel {
    /// The lane a swipe on `card` lands in.
    public func swipeTarget(of card: Card, _ direction: LaneSwipe) -> Lane? {
        LaneSwipe.neighbour(of: location(ofCard: card), in: board?.config.lanes ?? [], direction)
    }

    /// Move `card` one lane along (the same move as dragging it onto that lane). Returns the
    /// lane it moves to, `nil` when there is none that way.
    @discardableResult
    public func swipe(_ card: Card, _ direction: LaneSwipe) async -> Lane? {
        guard let lane = swipeTarget(of: card, direction) else { return nil }
        await moveCard(card, to: lane)
        return lane
    }
}

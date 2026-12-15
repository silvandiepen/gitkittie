import CoreGraphics
import Foundation

/// What a short tap with several fingers on the mark-up canvas asks for (Procreate's convention).
enum ReviewTouchTap: Equatable {
    case undo, redo
}

/// Tells a two- or three-finger TAP from a pinch or a pan, from the touches' own events. Pure logic: the
/// canvas feeds it touch down / move / up and asks what the sequence turned out to be.
///
/// A tap is: every finger down within `maxLandingSpread` of the first, nobody moved further than
/// `maxMovement`, and the last finger up within `maxDuration` of the first down. Two fingers is undo,
/// three is redo; anything else (one finger, four, a drag, a long press, a pinch) is nothing.
struct ReviewTouchTapClassifier {
    static let maxDuration: TimeInterval = 0.35
    static let maxLandingSpread: TimeInterval = 0.15
    static let maxMovement: CGFloat = 10

    private struct Finger {
        var origin: CGPoint
        var moved: CGFloat = 0
        var down = true
    }

    private var fingers: [Int: Finger] = [:]
    private var firstDown: TimeInterval?
    private var lastDown: TimeInterval = 0
    private var cancelled = false

    /// No finger has moved far enough to be a pinch or a pan yet: the sequence can still be a tap.
    var isTapCandidate: Bool {
        !cancelled && fingers.values.allSatisfy { $0.moved <= Self.maxMovement }
    }

    private var active: Int { fingers.values.filter(\.down).count }

    mutating func down(_ id: Int, at point: CGPoint, time: TimeInterval) {
        if active == 0 { reset() }
        if firstDown == nil { firstDown = time }
        lastDown = time
        fingers[id] = Finger(origin: point)
    }

    mutating func move(_ id: Int, to point: CGPoint) {
        guard var finger = fingers[id] else { return }
        finger.moved = max(finger.moved, hypot(point.x - finger.origin.x, point.y - finger.origin.y))
        fingers[id] = finger
    }

    /// A finger lifted. When it was the last one, says what the whole sequence was.
    mutating func up(_ id: Int, time: TimeInterval) -> ReviewTouchTap? {
        guard fingers[id] != nil else { return nil }
        fingers[id]?.down = false
        guard active == 0, let firstDown else { return nil }
        defer { reset() }
        guard isTapCandidate,
              lastDown - firstDown <= Self.maxLandingSpread,
              time - firstDown <= Self.maxDuration else { return nil }
        switch fingers.count {
        case 2: return .undo
        case 3: return .redo
        default: return nil
        }
    }

    /// The system took the touches away: this sequence is nothing.
    mutating func cancel() { reset() }

    private mutating func reset() {
        fingers = [:]
        firstDown = nil
        lastDown = 0
        cancelled = false
    }
}

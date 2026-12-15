import CoreGraphics
import XCTest

/// A two-finger tap undoes and a three-finger tap redoes; a pinch or pan never does.
final class ReviewTouchTapTests: XCTestCase {
    private func tap(fingers: Int, landing: TimeInterval = 0.02, lift: TimeInterval = 0.12, moving: CGFloat = 0) -> ReviewTouchTap? {
        var c = ReviewTouchTapClassifier()
        for id in 0..<fingers { c.down(id, at: CGPoint(x: CGFloat(100 + id * 40), y: 100), time: Double(id) * landing / Double(max(1, fingers - 1))) }
        for id in 0..<fingers { c.move(id, to: CGPoint(x: CGFloat(100 + id * 40) + moving, y: 100)) }
        var result: ReviewTouchTap?
        for id in 0..<fingers { result = c.up(id, time: lift) ?? result }
        return result
    }

    func testTwoFingerTapIsUndo() { XCTAssertEqual(tap(fingers: 2), .undo) }
    func testThreeFingerTapIsRedo() { XCTAssertEqual(tap(fingers: 3), .redo) }
    func testOneFingerTapIsNothing() { XCTAssertNil(tap(fingers: 1)) }
    func testFourFingersIsNothing() { XCTAssertNil(tap(fingers: 4)) }
    func testPinchIsNotATap() { XCTAssertNil(tap(fingers: 2, moving: 30)) }
    func testSmallJitterStillTaps() { XCTAssertEqual(tap(fingers: 2, moving: 6), .undo) }
    func testLongPressIsNotATap() { XCTAssertNil(tap(fingers: 2, lift: 0.8)) }
    func testSlowLandingIsNotATap() { XCTAssertNil(tap(fingers: 2, landing: 0.3, lift: 0.4)) }

    func testPinchStopsBeingATapCandidateOnceFarEnough() {
        var c = ReviewTouchTapClassifier()
        c.down(0, at: .zero, time: 0)
        c.down(1, at: CGPoint(x: 50, y: 0), time: 0.01)
        XCTAssertTrue(c.isTapCandidate)
        c.move(1, to: CGPoint(x: 80, y: 0))
        XCTAssertFalse(c.isTapCandidate)
    }

    func testANewSequenceStartsClean() {
        var c = ReviewTouchTapClassifier()
        c.down(0, at: .zero, time: 0); c.down(1, at: CGPoint(x: 40, y: 0), time: 0.01)
        c.move(0, to: CGPoint(x: 90, y: 0))
        _ = c.up(0, time: 0.1); _ = c.up(1, time: 0.1)
        c.down(5, at: .zero, time: 1); c.down(6, at: CGPoint(x: 40, y: 0), time: 1.01)
        _ = c.up(5, time: 1.1)
        XCTAssertEqual(c.up(6, time: 1.1), .undo)
    }
}

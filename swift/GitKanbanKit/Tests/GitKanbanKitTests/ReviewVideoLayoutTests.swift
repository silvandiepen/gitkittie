import CoreGraphics
import XCTest
@testable import GitKanbanKit

final class ReviewVideoLayoutTests: XCTestCase {
    private let screen = CGSize(width: 1512, height: 944)

    func testALargeVideoFitsTheScreenInItsOwnProportions() {
        let size = ReviewVideoLayout.windowSize(natural: CGSize(width: 3840, height: 2160), visible: screen)
        XCTAssertLessThanOrEqual(size.width, 1512 * 0.85 + 1)
        XCTAssertLessThanOrEqual(size.height, 944 * 0.85 + 1)
        XCTAssertEqual(size.width / size.height, 16.0 / 9.0, accuracy: 0.01)
    }

    func testAPortraitPhoneRecordingIsLimitedByHeight() {
        let size = ReviewVideoLayout.windowSize(natural: CGSize(width: 1179, height: 2556), visible: screen)
        XCTAssertEqual(size.height, (944 * 0.85).rounded(), accuracy: 1)
        XCTAssertEqual(size.width / size.height, 1179.0 / 2556.0, accuracy: 0.01)
    }

    func testASmallClipIsEnlargedAtMostTwice() {
        XCTAssertEqual(ReviewVideoLayout.windowSize(natural: CGSize(width: 480, height: 270), visible: screen), CGSize(width: 640, height: 360))
        XCTAssertEqual(ReviewVideoLayout.windowSize(natural: CGSize(width: 200, height: 100), visible: screen), CGSize(width: 400, height: 200))
        XCTAssertEqual(ReviewVideoLayout.windowSize(natural: CGSize(width: 1000, height: 500), visible: screen), CGSize(width: 1000, height: 500))
    }

    func testSpeedsIncludeSlowerAndNormal() {
        XCTAssertEqual(ReviewVideoLayout.speeds.first, 0.25)
        XCTAssertEqual(ReviewVideoLayout.speedName(1), "Normal")
        XCTAssertEqual(ReviewVideoLayout.speedName(0.5), "0.5×")
    }
}

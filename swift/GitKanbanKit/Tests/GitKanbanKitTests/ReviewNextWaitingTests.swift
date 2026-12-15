import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// After finishing a request, "Next Review" goes to the next one still waiting, in the order of the inbox list.
final class ReviewNextWaitingTests: XCTestCase {
    private func request(_ id: String, _ status: String = "pending") -> ReviewRequest {
        var request = Review.parse("""
        ---
        config: review
        id: \(id)
        title: \(id)
        items:
          - id: a
            file: a.png
            status: \(status)
        ---

        """, folder: id)
        request.origin = "repo"
        return request
    }

    func testGoesToTheNextWaitingOneAfterTheFinishedOne() {
        let list = [request("one"), request("two", "approved"), request("three"), request("four")]
        XCTAssertEqual(ReviewRequest.nextWaiting(after: list[0].ref, in: list)?.id, "three")
        // Finished (approved) and still in place: continue after it, skip answered ones.
        XCTAssertEqual(ReviewRequest.nextWaiting(after: list[1].ref, in: list)?.id, "three")
    }

    func testWrapsToEarlierWaitingOnesWhenNothingFollows() {
        let list = [request("one"), request("two", "approved"), request("three", "approved")]
        XCTAssertEqual(ReviewRequest.nextWaiting(after: list[2].ref, in: list)?.id, "one")
    }

    func testNilWhenNothingElseWaits() {
        let list = [request("one", "approved"), request("two", "rejected")]
        XCTAssertNil(ReviewRequest.nextWaiting(after: list[0].ref, in: list))
        XCTAssertNil(ReviewRequest.nextWaiting(after: list[0].ref, in: []))
    }

    func testSkipsTheFinishedRequestItselfAndRequestsNotAnswerable() {
        let list = [request("one"), request("two"), request("three")]
        XCTAssertEqual(ReviewRequest.nextWaiting(after: list[0].ref, in: list, isAnswerable: { $0.id != "two" })?.id, "three")
        XCTAssertNil(ReviewRequest.nextWaiting(after: list[0].ref, in: [list[0]]))
    }

    func testFinishedRequestMissingFromTheListStartsAtTheTop() {
        let list = [request("one"), request("two")]
        XCTAssertEqual(ReviewRequest.nextWaiting(after: request("gone").ref, in: list)?.id, "one")
    }
}

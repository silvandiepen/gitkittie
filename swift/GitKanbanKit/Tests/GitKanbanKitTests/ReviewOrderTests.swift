import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// Review requests are listed newest first, so the one an agent just asked for is on top.
final class ReviewOrderTests: XCTestCase {
    private func request(_ id: String, at date: String?) -> ReviewRequest {
        let stamp = date.map { "requested_at: \($0)\n" } ?? ""
        return Review.parse("---\nid: \(id)\ntitle: \(id)\n\(stamp)items: []\n---\n", folder: id)
    }

    func testNewestFirstWithUndatedLast() {
        let requests = [
            request("old", at: "2026-11-01T10:00:00Z"),
            request("undated-a", at: nil),
            request("new", at: "2026-11-23T10:00:00Z"),
            request("undated-b", at: nil),
            request("middle", at: "2026-11-10T10:00:00Z"),
        ]
        XCTAssertEqual(AppModel.newestFirst(requests).map(\.id), ["new", "middle", "old", "undated-a", "undated-b"])
    }

    private func request(_ id: String, day: Int, waiting: Bool) -> ReviewRequest {
        let status = waiting ? "pending" : "approved"
        return Review.parse("---\nid: \(id)\ntitle: \(id)\nrequested_at: 2026-11-\(String(format: "%02d", day))T10:00:00Z\nitems:\n  - {id: a, file: a.png, status: \(status)}\n---\n", folder: id)
    }

    /// "Show decided requests" lists a board's newest five decided ones until "Show all".
    func testDecidedRequestsAreLimitedPerBoardUntilShowAll() {
        let decided = (1...8).map { request("d\($0)", day: $0, waiting: false) }
        let requests = [request("w", day: 20, waiting: true)] + decided.reversed()
        XCTAssertEqual(requests.first?.summary.pending, 1)
        XCTAssertEqual(decided.first?.summary.pending, 0)

        let hidden = AppModel.reviewListSlice(requests, showDecided: false, showAll: false)
        XCTAssertEqual(hidden.requests.map(\.id), ["w"])
        XCTAssertEqual(hidden.hiddenDecided, 0)

        let few = AppModel.reviewListSlice(requests, showDecided: true, showAll: false)
        XCTAssertEqual(few.requests.map(\.id), ["w", "d8", "d7", "d6", "d5", "d4"])
        XCTAssertEqual(few.hiddenDecided, 3)

        // The open request stays listed even when it is older than the newest five.
        let keeping = AppModel.reviewListSlice(requests, showDecided: true, showAll: false, keep: decided[0].ref)
        XCTAssertEqual(keeping.requests.map(\.id), ["w", "d8", "d7", "d6", "d5", "d4", "d1"])
        XCTAssertEqual(keeping.hiddenDecided, 2)

        let all = AppModel.reviewListSlice(requests, showDecided: true, showAll: true)
        XCTAssertEqual(all.requests.count, 9)
        XCTAssertEqual(all.hiddenDecided, 0)
    }
}

final class ReviewRowStatusTests: XCTestCase {
    func testTheReviewsRowSaysWhetherItIsLoadingEmptyOrUpToDate() {
        let now = Date()
        XCTAssertEqual(AppModel.reviewRowStatus(loading: true, loaded: false, hasReviews: false, waiting: 0, checkedAt: nil, now: now),
                       "Loading reviews…")
        XCTAssertEqual(AppModel.reviewRowStatus(loading: true, loaded: true, hasReviews: true, waiting: 2, checkedAt: now, now: now),
                       "Checking for new reviews…")
        XCTAssertEqual(AppModel.reviewRowStatus(loading: false, loaded: true, hasReviews: false, waiting: 0, checkedAt: now, now: now),
                       "No review requests · checked just now")
        XCTAssertEqual(AppModel.reviewRowStatus(loading: false, loaded: true, hasReviews: true, waiting: 0, checkedAt: now, now: now),
                       "Nothing is waiting for you · checked just now")
        let earlier = now.addingTimeInterval(-300)
        let status = AppModel.reviewRowStatus(loading: false, loaded: true, hasReviews: true, waiting: 3, checkedAt: earlier, now: now)
        XCTAssertTrue(status.hasPrefix("3 waiting for you · checked "), status)
        XCTAssertFalse(status.hasSuffix("just now"), status)
        XCTAssertEqual(AppModel.reviewRowStatus(loading: false, loaded: false, hasReviews: false, waiting: 0, checkedAt: nil, now: now),
                       "Not checked yet")
    }
}

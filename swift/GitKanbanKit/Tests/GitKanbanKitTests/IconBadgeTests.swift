import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// The app icon counts what was chosen: reviews waiting, their items, changed tasks, or a status.
final class IconBadgeTests: XCTestCase {
    private func request(_ id: String, pending: Int, decided: Int = 0) -> ReviewRequest {
        var items = ""
        for n in 0..<pending { items += "  - { id: p\(n), file: p\(n).png, kind: image }\n" }
        for n in 0..<decided { items += "  - { id: d\(n), file: d\(n).png, kind: image, status: approved }\n" }
        return Review.parse("---\nconfig: review\nid: \(id)\ntitle: \(id)\nitems:\n\(items)---\n", folder: id)
    }

    func testEachChoiceCountsItsOwnThing() {
        let inbox = [
            BoardReviews(repoID: "r", boardFolder: "A", boardName: "A", users: [],
                         requests: [request("one", pending: 3), request("two", pending: 1), request("done", pending: 0, decided: 2)]),
            BoardReviews(repoID: "r", boardFolder: "B", boardName: "B", users: [], requests: [request("three", pending: 2)]),
        ]
        let boards = [
            BoardSummary(total: 9, changed: 2, active: [.init(name: "In Progress", count: 3), .init(name: "In Review", count: 1)]),
            BoardSummary(total: 4, changed: 1, active: [.init(name: "in progress", count: 2)]),
        ]
        func count(_ kind: IconBadge, _ status: String? = nil) -> Int {
            AppModel.iconBadgeCount(kind, inbox: inbox, boards: boards, status: status)
        }
        XCTAssertEqual(count(.reviews), 3, "requests with something waiting, not their items")
        XCTAssertEqual(count(.reviewItems), 6)
        XCTAssertEqual(count(.changedTasks), 3)
        XCTAssertEqual(count(.status, "In Progress"), 5, "the same lane name on every board, any case")
        XCTAssertEqual(count(.status, nil), 0)
        XCTAssertEqual(count(.off), 0)
    }
}

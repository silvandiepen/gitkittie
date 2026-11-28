import XCTest
import GitKittieKit
@testable import GitKanbanKit

@MainActor
final class ReviewMigrationTests: XCTestCase {
    func testInBoardRequestTakesPrecedenceOverLegacyCopy() async {
        let primary = InMemoryBoardSource(files: [
            "Board/review/new/review.md": "---\nid: same\ntitle: New copy\nitems: []\n---\n"
        ])
        let legacy = InMemoryBoardSource(files: [
            "Board/review/same/review.md": "---\nid: same\ntitle: Old copy\nitems: []\n---\n",
            "Board/review/old/review.md": "---\nid: old\ntitle: Legacy only\nitems: []\n---\n"
        ])

        let requests = await AppModel.loadBoardReviews(source: primary, legacySource: legacy,
                                                       projectFolder: "Board", primaryFolder: "Board/review")

        XCTAssertEqual(requests.map(\.id).sorted(), ["old", "same"])
        XCTAssertEqual(requests.first(where: { $0.id == "same" })?.title, "New copy")
        XCTAssertEqual(requests.first(where: { $0.id == "old" })?.sourceHint, .projectAssets)
    }

    func testLegacySourceIsOptionalDuringMigration() async {
        let primary = InMemoryBoardSource(files: [
            "Board/review/new/review.md": "---\nid: new\ntitle: New\nitems: []\n---\n"
        ])

        let requests = await AppModel.loadBoardReviews(source: primary, legacySource: nil,
                                                       projectFolder: "Board", primaryFolder: "Board/review")

        XCTAssertEqual(requests.map(\.id), ["new"])
        XCTAssertEqual(requests.first?.sourceHint, .primary)
    }
}

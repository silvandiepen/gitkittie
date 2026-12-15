import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// A comment on a review request as a whole: written once, merged like any other comment,
/// and found again with the rest.
final class RequestCommentTests: XCTestCase {
    private let base = """
    ---
    config: review
    id: PETS-9-icons
    title: Icons
    items:
      - id: cat
        file: cat.png
        kind: image
        status: approved
        comments:
          - by: sil
            at: "2026-12-10T10:00:00Z"
            text: Good
      - id: dog
        file: dog.png
        kind: image
    ---
    """

    func testARequestCommentMergesOnceAndIsReadBackFromASnapshot() throws {
        let at = ReviewEdit.now()
        let edit = ReviewEdit.requestComment(by: "sil", text: "Same style for all", at: at)
        let first = try Review.merge(base, edits: [edit])
        XCTAssertEqual(first.applied, [edit])
        let again = try Review.merge(first.text, edits: [edit])
        XCTAssertEqual(again.present, [edit], "a queued write sent twice adds it once")
        XCTAssertEqual(Review.parse(again.text, folder: "f").comments.count, 1)
        XCTAssertTrue(Review.edits(inSnapshot: first.text).contains(edit))
        XCTAssertFalse(edit.isDecision)
    }

    func testCommentThreadsPutTheRequestFirstThenTheFiles() throws {
        let text = try Review.appendRequestComment(base, by: "sil", body: "Overall: fine")
        let request = Review.parse(text, folder: "f")
        XCTAssertEqual(request.commentThreads.map(\.subject), [.request, .item("cat")])
        XCTAssertEqual(request.commentThreads.map(\.subject.entryID), [nil, "item:cat"])
        XCTAssertEqual(request.commentThreads.last?.status, .approved)
        XCTAssertEqual(request.commentCount, 2)
    }

    func testUnhandledRequestCommentsCountForTheAgent() throws {
        let before = Review.parse(base, folder: "f").summary.awaitingAgent
        var text = try Review.appendRequestComment(base, by: "sil", body: "Overall: fine",
                                                   at: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(Review.parse(text, folder: "f").summary.awaitingAgent, before + 1)
        text = try Review.markRequestCommentsHandled(text, at: Date(timeIntervalSince1970: 1_800_000_100))
        let handled = Review.parse(text, folder: "f")
        XCTAssertTrue(handled.unhandledComments.isEmpty)
        XCTAssertEqual(handled.summary.awaitingAgent, before)
    }
}

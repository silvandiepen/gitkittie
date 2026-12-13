import GitKittieKit
import XCTest
@testable import GitKanbanKit

final class ReviewDocumentTests: XCTestCase {
    private let plan = """
    # Plan

    Build the sync badge first.
    It shows the last sync time.

    - one
    - two


    ```swift
    let a = 1

    let b = 2
    ```
    ## Later
    Ship it.
    """

    func testSectionsCutAtBlankLinesHeadingsAndKeepCodeWhole() {
        XCTAssertEqual(ReviewDocument.sections(plan).map(\.text), [
            "# Plan",
            "Build the sync badge first.\nIt shows the last sync time.",
            "- one\n- two",
            "```swift\nlet a = 1\n\nlet b = 2\n```",
            "## Later",
            "Ship it.",
        ])
    }

    func testApplyingEditsKeepsEverythingElseAsItWas() {
        let edited = ReviewDocument.applying([1: "Build the sync badge last.", 5: "Ship it on Friday."], to: plan)
        XCTAssertEqual(edited, plan.replacingOccurrences(of: "Build the sync badge first.\nIt shows the last sync time.", with: "Build the sync badge last.")
            .replacingOccurrences(of: "Ship it.", with: "Ship it on Friday."))
        XCTAssertTrue(edited.contains("- two\n\n\n```swift"), "the double blank line is kept")
    }

    func testDiffPairsRewritesAndMarksWords() {
        let new = ReviewDocument.applying([1: "Build the sync badge last.", 2: ""], to: plan) + "\n\nNew ending."
        let changes = ReviewDocument.diff(old: plan, new: new)
        XCTAssertEqual(changes.first, .same("# Plan"))
        XCTAssertTrue(changes.contains(.changed(old: "Build the sync badge first.\nIt shows the last sync time.", new: "Build the sync badge last.")))
        XCTAssertTrue(changes.contains(.removed("- one\n- two")))
        XCTAssertEqual(changes.last, .added("New ending."))

        // One word changed: just that word.
        XCTAssertEqual(ReviewDocument.wordDiff(old: "Check every 15 minutes, all day.", new: "Check every 30 minutes, all day."),
                       [.same("Check every "), .removed("15 "), .added("30 "), .same("minutes, all day.")])
        // A rewritten phrase reads as one phrase out and one in, not interleaved small words.
        XCTAssertEqual(ReviewDocument.wordDiff(old: "Remind them by its usual time. The reminder goes to whoever fed it last.",
                                               new: "Remind them within 30 minutes of its usual time."),
                       [.same("Remind them "), .removed("by its usual time. The reminder goes to whoever fed it last."),
                        .added("within 30 minutes of its usual time.")])
    }

    func testARemarkQuotesItsPassageAndFindsItAgain() {
        let sections = ReviewDocument.sections(plan)
        let text = ReviewDocument.remarkText(quote: sections[1].text, remark: "Why first?")
        XCTAssertEqual(text, "> Build the sync badge first.\n> It shows the last sync time.\n\nWhy first?")
        let parsed = ReviewDocument.remark(in: text)
        XCTAssertEqual(parsed?.remark, "Why first?")
        XCTAssertEqual(parsed.flatMap { ReviewDocument.section(for: $0.quote, in: sections) }, 1)
        XCTAssertNil(ReviewDocument.remark(in: "Looks good"))
        XCTAssertNil(ReviewDocument.remark(in: "> only a quote"))
    }

    func testTheEditsCommentCarriesADiff() {
        let new = ReviewDocument.applying([5: "Ship it on Friday."], to: plan)
        let text = ReviewDocument.editsText(file: "docs/plan.md", attachment: "annotations/plan-1.md", old: plan, new: new)
        XCTAssertTrue(text.hasPrefix("Suggested edits to plan.md (1 change); the whole edited file is annotations/plan-1.md."))
        XCTAssertTrue(text.hasSuffix("```diff\n- Ship it.\n+ Ship it on Friday.\n```"))
        XCTAssertTrue(ReviewDocument.isEditedCopy("annotations/plan-1.md"))
        XCTAssertFalse(ReviewDocument.isEditedCopy("annotations/shot-1.png"))
    }
}

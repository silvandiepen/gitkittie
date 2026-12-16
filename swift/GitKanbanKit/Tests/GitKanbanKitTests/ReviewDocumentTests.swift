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

    func testHTMLIsAPageByExtensionAndStaysKindOther() {
        XCTAssertTrue(ReviewDocument.isWebPage("listen.html"))
        XCTAssertTrue(ReviewDocument.isWebPage("a/Mock.HTM"))
        XCTAssertFalse(ReviewDocument.isWebPage("notes.md"))
        XCTAssertFalse(ReviewDocument.isWebPage("page.html.png"))
        XCTAssertEqual(ReviewKind.forFile("listen.html"), .other)
        let review = Review.parse("---\nconfig: review\nid: r\nitems:\n  - id: p\n    file: prototype.html\n    kind: other\n    status: pending\n    comments: []\n---\n", folder: "r")
        XCTAssertEqual(review.items.first?.kind, .other)
        XCTAssertTrue(ReviewDocument.isWebPage(review.items[0].file))
    }

    func testWebPagePolicyKeepsTheCardInsideTheRequestFolder() {
        let root = URL(fileURLWithPath: "/tmp/req")
        func decide(_ s: String, main: Bool = true, link: Bool = false) -> ReviewWebPolicy.Decision {
            ReviewWebPolicy.decide(url: URL(string: s), root: root, isMainFrame: main, isLinkClick: link)
        }
        XCTAssertEqual(decide("file:///tmp/req/page.html"), .allow)
        XCTAssertEqual(decide("file:///tmp/req/sub/a.html", link: true), .allow)
        XCTAssertEqual(decide("file:///tmp/req/../secret.html"), .block)
        XCTAssertEqual(decide("file:///tmp/request2/x.html"), .block)
        XCTAssertEqual(decide("file:///etc/passwd", main: false), .block)
        XCTAssertEqual(decide("https://example.com", link: true), .openExternally)
        XCTAssertEqual(decide("mailto:a@b.c", link: true), .openExternally)
        XCTAssertEqual(decide("https://example.com"), .block)
        XCTAssertEqual(decide("https://example.com", main: false), .allow)
        XCTAssertEqual(decide("javascript:alert(1)"), .block)
        XCTAssertEqual(decide("about:blank"), .allow)
    }
}

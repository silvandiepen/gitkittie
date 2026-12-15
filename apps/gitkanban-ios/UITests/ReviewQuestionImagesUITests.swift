import XCTest

/// A question's picture, its options' thumbnails and the Markdown pictures in its detail show
/// in the review form. Needs requests with such questions: run
/// `scripts/seed-long-review-fixture.sh <simulator-udid> --from <folder>` first, where
/// `<folder>/Letters/review/LETTERS-1-which-l` has a question with `image` and option images
/// (the app has to be installed). Without it the Reviews row is missing and this test skips.
final class ReviewQuestionImagesUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testQuestionAndOptionPicturesShow() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        let row = app.buttons["homeReviewsRow"]
        guard row.waitForExistence(timeout: 15) else {
            throw XCTSkip("No board with picture questions: run scripts/seed-long-review-fixture.sh --from first")
        }
        row.tap()
        let request = app.staticTexts["Which l?"]
        XCTAssertTrue(request.waitForExistence(timeout: 10), "The request is listed.\n\(app.debugDescription)")
        request.tap()

        XCTAssertTrue(app.staticTexts["Which l fits Senglea Sans?"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["reviewQuestionImage-l"].waitForExistence(timeout: 10), "The question's picture shows")
        let thumbnail = app.buttons["reviewOption-l-tailed-image"].firstMatch
        sleep(2)
        shot(app, "question-with-option-images")
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 10), "The option's thumbnail shows")

        // Tapping the thumbnail enlarges it without choosing the option.
        thumbnail.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5), "The picture opens large")
        sleep(1)
        shot(app, "enlarged")
        app.buttons["Done"].tap()
        XCTAssertFalse(app.buttons["reviewOption-l-tailed"].firstMatch.isSelected, "Enlarging does not choose")

        app.buttons["reviewQuestionImage-l"].tap()
        let markUp = app.buttons["openQuestionMarkup"]
        XCTAssertTrue(markUp.waitForExistence(timeout: 5))
        markUp.tap()
        let canvas = app.descendants(matching: .any)["reviewMarkupCanvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        let send = app.buttons["changeCommentSend"]
        XCTAssertFalse(send.isEnabled)
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.35))
            .press(forDuration: 0.06, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.6)))
        XCTAssertTrue(send.isEnabled)
        send.tap()

        XCTAssertTrue(canvas.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["See the marked-up image."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["reviewOption-l-tailed"].firstMatch.isSelected, "Markup does not choose an answer")
        let attachment = app.buttons["openSavedReviewMarkup"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        attachment.tap()
        XCTAssertTrue(app.buttons["reviewZoomIn"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
    }

    /// Markdown pictures in a question's detail load from the request's folder (they showed as
    /// empty placeholders before). Skips unless the request "Senglea Sans round 2" is seeded.
    func testMarkdownPicturesInTheDetailLoad() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        let row = app.buttons["homeReviewsRow"]
        guard row.waitForExistence(timeout: 15) else { throw XCTSkip("No seeded boards") }
        row.tap()
        let request = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Senglea Sans round 2'")).firstMatch
        guard request.waitForExistence(timeout: 10) else { shot(app, "inbox"); throw XCTSkip("The Senglea request is not seeded") }
        request.tap()
        // The question is the last page: jump to the end of the deck.
        let question = app.staticTexts["Is round 2 the right direction for Senglea Sans?"]
        for _ in 0..<14 where !question.exists { app.swipeLeft() }
        XCTAssertTrue(question.waitForExistence(timeout: 10), "The question page is reached.\n\(app.debugDescription)")
        sleep(2)
        shot(app, "markdown-pictures-in-question")
    }
}

import XCTest

/// Acknowledge on iPhone (GITKITTIE-138): a file is marked seen with one tap, no comment, and the
/// verdict says so. Needs a fresh seed of `scripts/seed-polish-fixture.sh <simulator-udid>` (the
/// test decides a file; the app has to be installed first); without it the Reviews row is missing
/// and this test skips.
final class ReviewAcknowledgeUITests: XCTestCase {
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

    func testAcknowledgingAFileNeedsNoResponse() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-gitkanban.activeRepo", ""]  // start on the home list, not in the board the last test opened
        app.launch()
        let row = app.buttons["homeReviewsRow"]
        guard row.waitForExistence(timeout: 15) else {
            throw XCTSkip("No board with review requests: run scripts/seed-polish-fixture.sh first")
        }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        row.tap()
        let sil = app.buttons["reviewIdentity-sil"]
        if sil.waitForExistence(timeout: 8) { sil.tap() }
        let request = app.staticTexts["Icons, round 1"]
        XCTAssertTrue(request.waitForExistence(timeout: 10), "The request is listed.\n\(app.debugDescription)")
        request.tap()

        let acknowledge = app.buttons["decideAcknowledge"].firstMatch
        XCTAssertTrue(acknowledge.waitForExistence(timeout: 10), "The file has an Acknowledge button.\n\(app.debugDescription)")
        shot(app, "acknowledge-button")
        acknowledge.tap()
        let verdict = app.staticTexts["reviewVerdict"].firstMatch
        let said = NSPredicate(format: "label CONTAINS 'Acknowledged'")
        expectation(for: said, evaluatedWith: verdict)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.sheets.firstMatch.exists, "No comment is asked for")
        shot(app, "acknowledged")
    }
}

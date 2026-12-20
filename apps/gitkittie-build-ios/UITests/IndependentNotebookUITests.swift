import XCTest

final class IndependentNotebookUITests: XCTestCase {
    func testIndependentNotebookPersistsText() throws {
        guard let bundleID = ProcessInfo.processInfo.environment["GITKITTIE_INDEPENDENT_NOTEBOOK_BUNDLE_ID"] else {
            throw XCTSkip("Install the independent notebook acceptance app and provide its bundle identifier.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Notebook"].waitForExistence(timeout: 15))
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Your note"))
            .matching(NSPredicate(format: "elementType == %d OR elementType == %d",
                                  XCUIElement.ElementType.textView.rawValue, XCUIElement.ElementType.textField.rawValue)).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let note = "Acceptance " + UUID().uuidString.prefix(8)
        field.typeText(note)
        XCTAssertTrue(app.buttons["View Note"].waitForExistence(timeout: 10))
        app.buttons["View Note"].tap()
        XCTAssertTrue(app.navigationBars["Note"].waitForExistence(timeout: 10))
        let saved = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", note)).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Notebook"].waitForExistence(timeout: 10))
        app.buttons["View Note"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Independent notebook saved text after relaunch"
        attachment.lifetime = .keepAlways
        add(attachment)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
    }

    func testIndependentNotebookSurvivesRebuild() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let bundleID = environment["GITKITTIE_INDEPENDENT_NOTEBOOK_BUNDLE_ID"],
              let savedNote = environment["GITKITTIE_INDEPENDENT_SAVED_NOTE"] else {
            throw XCTSkip("Rebuild the acceptance app and supply its previously entered note.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Notebook"].waitForExistence(timeout: 15))
        let link = app.buttons["View Saved Note"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        XCTAssertTrue(link.isEnabled)
        link.tap()
        XCTAssertTrue(app.navigationBars["Note"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", savedNote)).firstMatch.waitForExistence(timeout: 10))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Edited Independent Notebook retains saved note"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

}

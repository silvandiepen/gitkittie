import XCTest

final class IndependentFormUITests: XCTestCase {
    func testFormControlsPersistAfterRelaunch() throws {
        guard let bundleID = ProcessInfo.processInfo.environment["GITKITTIE_INDEPENDENT_FORM_BUNDLE_ID"] else {
            throw XCTSkip("Install the independent form acceptance app and supply its bundle identifier.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Form"].waitForExistence(timeout: 15))
        let name = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND (elementType == %d OR elementType == %d)",
            "Name", XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.textView.rawValue)).firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        let entered = ProcessInfo.processInfo.environment["GITKITTIE_INDEPENDENT_FORM_NAME"] ?? "Form acceptance"
        name.tap()
        if let old = name.value as? String, old != "Enter a name" {
            name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        name.typeText(entered)
        let quantity = app.textFields["Quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 10))
        quantity.tap()
        let priorQuantity = try XCTUnwrap(quantity.value as? String)
        quantity.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: priorQuantity.count) + "42")
        app.swipeUp()
        let reminder = app.switches["Reminder"]
        XCTAssertTrue(reminder.waitForExistence(timeout: 10))
        if reminder.value as? String != "1" {
            reminder.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        let priority = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Priority")).firstMatch
        XCTAssertTrue(priority.waitForExistence(timeout: 10))
        priority.tap()
        app.buttons["High"].tap()
        let summary = app.buttons["View Summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertTrue(summary.isEnabled)
        summary.tap()
        try assertSummary(app, name: entered)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Form"].waitForExistence(timeout: 15))
        summary.tap()
        try assertSummary(app, name: entered)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Independent form retains number, switch, choice and name"
        attachment.lifetime = .keepAlways
        add(attachment)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
    }

    func testFormControlsSurviveRebuild() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let bundleID = environment["GITKITTIE_INDEPENDENT_FORM_BUNDLE_ID"],
              let name = environment["GITKITTIE_INDEPENDENT_FORM_NAME"] else {
            throw XCTSkip("Rebuild the independent form and supply its previously entered name.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Form"].waitForExistence(timeout: 15))
        let summary = app.buttons["View Saved Summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertTrue(summary.isEnabled)
        summary.tap()
        try assertSummary(app, name: name)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Independent form retained every value after an on-device rebuild"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertSummary(_ app: XCUIApplication, name: String) throws {
        XCTAssertTrue(app.navigationBars["Summary"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.waitForExistence(timeout: 10))
        for value in ["42", "On", "High"] {
            XCTAssertTrue(app.staticTexts[value].exists, "Expected saved value: \(value)")
        }
    }
}

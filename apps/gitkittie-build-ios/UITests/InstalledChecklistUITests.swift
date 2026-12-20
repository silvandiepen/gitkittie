import XCTest

final class InstalledChecklistUITests: XCTestCase {
    func testChecklistItemSurvivesRelaunch() throws {
        guard let bundleID = ProcessInfo.processInfo.environment["GITKITTIE_CHECKLIST_BUNDLE_ID"] else {
            throw XCTSkip("Install the generated checklist acceptance app and provide its bundle identifier.")
        }
        continueAfterFailure = false
        let interruption = addUIInterruptionMonitor(withDescription: "Dismiss nearby accessory setup") { alert in
            if alert.textViews.matching(NSPredicate(format: "label == %@", "AirTag")).firstMatch.exists && alert.buttons["Close"].exists {
                alert.buttons["Close"].tap()
                return true
            }
            return false
        }
        defer { removeUIInterruptionMonitor(interruption) }
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launch()
        XCTAssertTrue(app.navigationBars["Checklist Acceptance"].waitForExistence(timeout: 15))
        let item = "Acceptance " + UUID().uuidString.prefix(8)
        let field = app.textFields["New item"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(item)
        app.buttons["Add Item"].tap()
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", item)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.navigationBars["Item"].waitForExistence(timeout: 10))
        // The installed app is the dedicated iPhone 14 Pro test fixture. Its native
        // switch is in the trailing edge of the second detail row. The platform's
        // AX snapshot of that switch has timed out, so exercise the visible control
        // and verify the resulting accessible list value after a real relaunch.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.286)).tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Checklist Acceptance"].waitForExistence(timeout: 10))
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(row.value as? String, "Completed")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Checklist item remains completed after relaunch"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}

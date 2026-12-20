import XCTest
import UIKit

final class IndependentChecklistUITests: XCTestCase {
    func testIndependentChecklistPersistsCompletion() throws {
        guard let bundleID = ProcessInfo.processInfo.environment["GITKITTIE_INDEPENDENT_CHECKLIST_BUNDLE_ID"] else {
            throw XCTSkip("Install the independent checklist acceptance app and provide its bundle identifier.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Checklist"].waitForExistence(timeout: 15))
        let first = "First " + UUID().uuidString.prefix(6)
        let second = "Second " + UUID().uuidString.prefix(6)
        let field = app.textFields["New item"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        for item in [first, second] {
            field.tap()
            field.typeText(item)
            app.buttons["Add Item"].tap()
        }
        let firstRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", first)).firstMatch
        let secondRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", second)).firstMatch
        XCTAssertTrue(firstRow.waitForExistence(timeout: 10))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10))
        firstRow.tap()
        XCTAssertTrue(app.navigationBars["Item"].waitForExistence(timeout: 10))
        let toggle = app.switches["Completed"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Checklist"].waitForExistence(timeout: 10))
        XCTAssertTrue(firstRow.waitForExistence(timeout: 10))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10))
        XCTAssertEqual(firstRow.value as? String, "Completed")
        XCTAssertEqual(secondRow.value as? String, "Incomplete")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Independent checklist retains completion and separate items"
        attachment.lifetime = .keepAlways
        add(attachment)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
    }

    func testChangedChecklistPreservesItems() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let bundleID = environment["GITKITTIE_INDEPENDENT_CHECKLIST_BUNDLE_ID"],
              let first = environment["GITKITTIE_INDEPENDENT_FIRST_ITEM"],
              let second = environment["GITKITTIE_INDEPENDENT_SECOND_ITEM"] else {
            throw XCTSkip("Install the changed checklist fixture and supply the two previously created items.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launch()
        XCTAssertTrue(app.navigationBars["Independent Checklist"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Add Packing Item"].waitForExistence(timeout: 10))
        let firstRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", first)).firstMatch
        let secondRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", second)).firstMatch
        XCTAssertTrue(firstRow.waitForExistence(timeout: 10))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10))
        XCTAssertEqual(firstRow.value as? String, "Completed")
        XCTAssertEqual(secondRow.value as? String, "Incomplete")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Changed checklist retains its two saved items"
        attachment.lifetime = .keepAlways
        add(attachment)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
    }

    func testChecklistWithVoiceOverAndLargeText() throws {
        guard let bundleID = ProcessInfo.processInfo.environment["GITKITTIE_INDEPENDENT_CHECKLIST_BUNDLE_ID"] else {
            throw XCTSkip("Install the checklist fixture and provide its bundle identifier.")
        }
        continueAfterFailure = false
        XCTAssertTrue(UIAccessibility.isVoiceOverRunning, "Enable VoiceOver on the test device before running this check.")
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let alert = system.alerts.firstMatch
            guard alert.exists else { break }
            let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            let button: XCUIElement
            if text.contains("VoiceOver"), text.contains("Notifications") {
                button = try XCTUnwrap(alert.buttons.allElementsBoundByIndex.first { $0.label.contains("Allow") && $0.label != "Allow" })
            } else if text.contains("GitKittie Build"), text.contains("Independent Checklist"), alert.buttons["Cancel"].exists {
                button = alert.buttons["Cancel"]
            } else {
                XCTFail("An unexpected system alert interrupted the VoiceOver test.")
                return
            }
            // With VoiceOver enabled a single tap selects an accessibility
            // element and the subsequent double tap activates that selection.
            button.tap()
            if alert.exists { button.doubleTap() }
            XCTAssertTrue(alert.waitForNonExistence(timeout: 10))
        }
        XCTAssertTrue(app.navigationBars["Independent Checklist"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.textFields["New item"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Add")).firstMatch.exists)
        app.swipeRight()
        app.swipeRight()
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Checklist with VoiceOver enabled and largest Dynamic Type"
        attachment.lifetime = .keepAlways
        add(attachment)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
    }


    func testDeclineVoiceOverNotificationPrompt() throws {
        guard ProcessInfo.processInfo.environment["GITKITTIE_DISMISS_VOICEOVER_NOTICE"] == "1" else {
            throw XCTSkip("Only run when preparing a dedicated accessibility test device.")
        }
        XCTAssertFalse(UIAccessibility.isVoiceOverRunning)
        let builder = XCUIApplication(bundleIdentifier: "app.hakobs.gitkittie.build")
        builder.activate()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for app in [system, builder] {
            let alert = app.alerts.firstMatch
            guard alert.exists else { continue }
            let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            if text.contains("VoiceOver"), text.contains("Notifications") {
                let decline = alert.buttons.allElementsBoundByIndex.first { $0.label.contains("Allow") && $0.label != "Allow" }
                try XCTUnwrap(decline).tap()
                XCTAssertTrue(alert.waitForNonExistence(timeout: 10))
            } else if text.contains("GitKittie Build"), text.contains("Independent Checklist"), alert.buttons["Cancel"].exists {
                alert.buttons["Cancel"].tap()
                XCTAssertTrue(alert.waitForNonExistence(timeout: 10))
            }
        }
    }

}

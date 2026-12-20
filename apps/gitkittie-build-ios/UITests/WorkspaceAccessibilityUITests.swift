import XCTest
import UIKit

final class WorkspaceAccessibilityUITests: XCTestCase {
    func testSavedWorkspaceAtAccessibilityTextSize() throws {
        continueAfterFailure = false
        let interruption = addUIInterruptionMonitor(withDescription: "Dismiss nearby accessory setup") { alert in
            if alert.textViews.matching(NSPredicate(format: "label == %@", "AirTag")).firstMatch.exists && alert.buttons["Close"].exists {
                alert.buttons["Close"].tap()
                return true
            }
            return false
        }
        defer { removeUIInterruptionMonitor(interruption) }
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        guard app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20) else {
            XCTFail("The saved workspace did not open.")
            return
        }
        if app.staticTexts["From idea to iPhone app"].exists || app.buttons["Create SwiftUI Project"].exists {
            throw XCTSkip("This device needs an existing local SwiftUI project for the read-only workspace audit.")
        }
        guard reveal("View and Edit Swift Source", in: app) else {
            XCTFail("The saved workspace did not expose its Swift source entry.")
            return
        }
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "View and Edit Swift Source")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Project Files"].waitForExistence(timeout: 10))
        let starter = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "StarterApp.swift")).firstMatch
        XCTAssertTrue(starter.waitForExistence(timeout: 10), app.staticTexts.allElementsBoundByIndex.map(\.label).filter { $0.contains("Could not load") }.joined(separator: " "))
        starter.tap()
        XCTAssertTrue(app.navigationBars["Swift Source"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Source file: StarterApp.swift"].exists)
        let editor = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Swift source code")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "The source editor should expose its purpose to accessibility services.")
        XCTAssertTrue(editor.isHittable)
        capture("Swift source editor at largest accessibility text size", in: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 10))
        XCTAssertTrue(reveal("Capture Screenshot Feedback", in: app, reverse: true))
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Capture Screenshot Feedback")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Capture Feedback"].waitForExistence(timeout: 10))
        XCTAssertTrue(reveal("build.feedback.description", in: app))
        let description = app.descendants(matching: .any)["build.feedback.description"].firstMatch
        XCTAssertEqual(description.label, "Feedback description")
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        capture("Screenshot feedback description at largest accessibility text size", in: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
        app.buttons["Cancel"].tap()
    }

    func testWorkspaceWithVoiceOver() throws {
        guard let verificationID = ProcessInfo.processInfo.environment["GITKITTIE_WORKSPACE_VERIFICATION_ID"] else {
            throw XCTSkip("Provide the isolated normal onboarding project for the workspace audit.")
        }
        continueAfterFailure = false
        XCTAssertTrue(UIAccessibility.isVoiceOverRunning, "Enable VoiceOver on the dedicated iPhone before testing.")
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = verificationID
        app.launch()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
        app.swipeRight()
        capture("VoiceOver focus in workspace", in: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])

        for (label, title) in [("Build History", "Build History"), ("Projects", "Projects"),
                               ("Project Plan and Checklist", "Project Plan"), ("Project Board", "Project Board"),
                               ("Import Git Revision", "Import Git Revision"), ("Agent Settings and Backup", "Agent Settings"),
                               ("View and Edit Swift Source", "Project Files"), ("Capture Screenshot Feedback", "Capture Feedback")] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
            for _ in 0..<12 {
                if row.exists { break }
                app.swipeRight()
            }
            XCTAssertTrue(row.exists, "The workspace must expose \(label) to VoiceOver.")
            row.tap()
            if !app.navigationBars[title].waitForExistence(timeout: 2) { row.doubleTap() }
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            app.swipeRight()
            capture("VoiceOver focus in \(title)", in: app)
            try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])

            if title == "Capture Feedback" {
                let cancel = app.buttons["Cancel"]
                cancel.tap()
                if !app.navigationBars["GitKittie Build"].waitForExistence(timeout: 2) { cancel.doubleTap() }
            } else {
                let back = app.navigationBars[title].buttons.firstMatch
                back.tap()
                if !app.navigationBars["GitKittie Build"].waitForExistence(timeout: 2) { back.doubleTap() }
            }
            XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 10))
        }
    }

    func testSourceComparisonWithVoiceOverAtLargestTextSize() throws {
        guard let verificationID = ProcessInfo.processInfo.environment["GITKITTIE_WORKSPACE_VERIFICATION_ID"] else {
            throw XCTSkip("Provide the isolated workspace containing a prior source checkpoint.")
        }
        continueAfterFailure = false
        XCTAssertTrue(UIAccessibility.isVoiceOverRunning, "Enable VoiceOver on the dedicated iPhone before testing.")
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = verificationID
        app.launch()

        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
        let source = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "View and Edit Swift Source")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        source.tap()
        if !app.navigationBars["Project Files"].waitForExistence(timeout: 2) { source.doubleTap() }
        XCTAssertTrue(app.navigationBars["Project Files"].waitForExistence(timeout: 10))
        let file = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "IndependentProject.swift")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        file.tap()
        if !app.navigationBars["Swift Source"].waitForExistence(timeout: 2) { file.doubleTap() }
        XCTAssertTrue(app.navigationBars["Swift Source"].waitForExistence(timeout: 10))
        let editor = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Swift source code")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        print("GITKITTIE_SOURCE_EDITOR_READY_FOR_LARGE_TEXT")
        let version = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Version")).firstMatch
        XCTAssertTrue(version.waitForExistence(timeout: 30), "The version menu must adapt when the system switches to accessibility text size.")
        app.swipeRight()
        capture("VoiceOver source editor at largest text size", in: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
        version.tap()
        let changes = app.buttons["Changes"]
        if !changes.waitForExistence(timeout: 2) { version.doubleTap() }
        XCTAssertTrue(changes.waitForExistence(timeout: 10))
        changes.tap()
        let line = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@", "unchanged line", "added line", "removed line")).firstMatch
        if !line.waitForExistence(timeout: 2), changes.exists { changes.doubleTap() }
        XCTAssertTrue(line.waitForExistence(timeout: 15), "Comparison rows must tell VoiceOver their change and line number.")
        app.swipeRight()
        capture("VoiceOver source comparison at largest text size", in: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
    }

    private func reveal(_ label: String, in app: XCUIApplication, reverse: Bool = false) -> Bool {
        let element = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label)).firstMatch
        for _ in 0..<30 {
            if element.exists && element.isHittable { return true }
            if reverse { app.swipeDown() } else { app.swipeUp() }
        }
        return element.exists && element.isHittable
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

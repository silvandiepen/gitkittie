import XCTest
import UIKit
import Vision

final class FeedbackAcceptanceUITests: XCTestCase {
    private let prompt = "Add a Copy Name action. Quote the exact underlined value from the screenshot in the follow-up ticket."

    func testDrawAndSaveFeedbackFromActualScreenshot() throws {
        let app = try openWorkspace(allowCodex: true)
        let capture = app.buttons["Capture Screenshot Feedback"]
        XCTAssertTrue(reveal(capture, in: app))
        capture.tap()
        XCTAssertTrue(app.navigationBars["Capture Feedback"].waitForExistence(timeout: 10))
        let screenshot = app.descendants(matching: .any)["build.feedback.screenshot"].firstMatch
        XCTAssertTrue(screenshot.waitForExistence(timeout: 10))
        XCTAssertEqual(screenshot.label, "App screenshot")
        XCTAssertEqual(screenshot.value as? String, "No marks")

        func drawUnderline() {
            screenshot.coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.27))
                .press(forDuration: 0.05, thenDragTo: screenshot.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.27)))
        }
        drawUnderline()
        XCTAssertEqual(screenshot.value as? String, "1 mark")
        let undo = app.buttons["Undo Mark"]
        XCTAssertTrue(reveal(undo, in: app))
        undo.tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.25))
            .press(forDuration: 0, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.72)))
        XCTAssertTrue(reveal(screenshot, in: app, reverse: true))
        XCTAssertEqual(screenshot.value as? String, "No marks")
        drawUnderline()
        XCTAssertEqual(screenshot.value as? String, "1 mark")
        attach("Actual screenshot with a manually drawn underline", app: app)

        let description = app.descendants(matching: .any)["build.feedback.description"].firstMatch
        XCTAssertTrue(reveal(description, in: app))
        description.tap()
        description.typeText(prompt)
        let triage = app.switches["Create Follow-Up Tickets with Codex"]
        XCTAssertTrue(reveal(triage, in: app))
        let automatic = triage.value as? String == "1"
        app.buttons["Save"].tap()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 10))
        let board = app.buttons["Project Board"]
        XCTAssertTrue(reveal(board, in: app, reverse: true))
        board.tap()
        XCTAssertTrue(app.navigationBars["Project Board"].waitForExistence(timeout: 10))
        let feedback = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Copy Name action")).firstMatch
        XCTAssertTrue(reveal(feedback, in: app))
        feedback.tap()
        let attachment = app.images["Annotated screenshot"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
        if !automatic {
            let create = app.buttons["Create Follow-Up Tickets with Codex"]
            XCTAssertTrue(reveal(create, in: app))
            create.tap()
        }
        XCTAssertTrue(reveal(app.buttons["Create Follow-Up Tickets with Codex"], in: app))
        let done = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Codex added")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 120), "The actual screenshot must produce a saved follow-up ticket.")
        attach("Saved Codex follow-up status", app: app)
        app.navigationBars.buttons.firstMatch.tap()
        let followUp = app.buttons.containing(NSPredicate(format: "label CONTAINS[c] %@", "Form acceptance 42")).firstMatch
        XCTAssertTrue(reveal(followUp, in: app), "The follow-up must quote the actual marked value.")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
        XCTAssertTrue(reveal(board, in: app))
        board.tap()
        XCTAssertTrue(reveal(feedback, in: app))
        feedback.tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
    }

    func testRetrySavedFeedbackAndReopen() throws {
        let app = try openWorkspace(allowCodex: true)
        let board = app.buttons["Project Board"]
        XCTAssertTrue(reveal(board, in: app))
        board.tap()
        let feedback = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Add a Copy Name action.")).firstMatch
        XCTAssertTrue(reveal(feedback, in: app))
        feedback.tap()
        XCTAssertTrue(app.images["Annotated screenshot"].waitForExistence(timeout: 10))
        let create = app.buttons["Create Follow-Up Tickets with Codex"]
        XCTAssertTrue(reveal(create, in: app))
        create.tap()
        let status = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Codex added")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 120))
        attach("Codex created a follow-up from saved feedback", app: app)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
        XCTAssertTrue(reveal(board, in: app))
        board.tap()
        XCTAssertTrue(reveal(feedback, in: app))
        feedback.tap()
        XCTAssertTrue(app.images["Annotated screenshot"].waitForExistence(timeout: 10))
        let followUps = app.staticTexts["Follow-up tickets"]
        XCTAssertTrue(reveal(followUps, in: app))
        attach("Saved follow-up and annotation survived relaunch", app: app)
    }

    func testSavedFeedbackReopensWithLinkedTicket() throws {
        let app = try openWorkspace()
        let board = app.buttons["Project Board"]
        let feedback = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Add a Copy Name action.")).firstMatch
        let linked = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Add a Copy Name action to the summary screen")).firstMatch
        for pass in 0..<2 {
            if pass == 1 {
                app.terminate()
                app.launch()
                XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
            }
            XCTAssertTrue(reveal(board, in: app))
            board.tap()
            XCTAssertTrue(reveal(feedback, in: app))
            feedback.tap()
            XCTAssertTrue(app.images["Annotated screenshot"].waitForExistence(timeout: 10))
            XCTAssertTrue(reveal(linked, in: app))
            attach("Saved screenshot follow-up, pass \(pass + 1)", app: app)
        }
    }

    func testImportActualScreenshotFromFiles() throws {
        guard let verificationID = ProcessInfo.processInfo.environment["GITKITTIE_WORKSPACE_VERIFICATION_ID"] else {
            throw XCTSkip("Provide the isolated project and actual screenshot fixture.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = verificationID
        app.launchEnvironment["GITKITTIE_BUILD_FEEDBACK_FILE_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
        let capture = app.buttons["Capture Screenshot Feedback"]
        XCTAssertTrue(reveal(capture, in: app))
        capture.tap()
        let export = app.buttons["Export Test Screenshot"]
        XCTAssertTrue(reveal(export, in: app))
        export.tap()
        let onPhone = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "On My iPhone")).firstMatch
        if !onPhone.waitForExistence(timeout: 5) {
            let browse = app.buttons["Browse"].firstMatch
            if browse.waitForExistence(timeout: 2) { browse.tap() }
        }
        attach("System export location", app: app)
        XCTAssertTrue(onPhone.waitForExistence(timeout: 10), "Save the test image locally on the dedicated phone.")
        onPhone.tap()
        let save = app.buttons["Save"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        let replace = app.alerts.buttons["Replace"]
        if replace.waitForExistence(timeout: 2) { replace.tap() }
        XCTAssertTrue(app.navigationBars["Capture Feedback"].waitForExistence(timeout: 10))
        let importer = app.buttons["Import Screenshot from Files"]
        XCTAssertTrue(reveal(importer, in: app))
        importer.tap()
        let screenshotFile = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "FeedbackAcceptanceScreenshot")).firstMatch
        if !screenshotFile.waitForExistence(timeout: 5) {
            let local = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "On My iPhone")).firstMatch
            if !local.exists && app.buttons["Browse"].exists { app.buttons["Browse"].tap() }
            if local.exists { local.tap() }
        }
        XCTAssertTrue(screenshotFile.waitForExistence(timeout: 10))
        screenshotFile.tap()
        let imported = app.descendants(matching: .any)["build.feedback.screenshot"].firstMatch
        XCTAssertTrue(imported.waitForExistence(timeout: 10))
        XCTAssertEqual(imported.label, "App screenshot")
        XCTAssertEqual(imported.value as? String, "No marks")
        attach("Actual screenshot imported through the Files picker", app: app)
        app.buttons["Cancel"].tap()
    }

    func testImportActualScreenshotFromPhotos() throws {
        guard let verificationID = ProcessInfo.processInfo.environment["GITKITTIE_WORKSPACE_VERIFICATION_ID"] else {
            throw XCTSkip("Provide the isolated project and the actual screenshot saved to the dedicated phone’s Photos library.")
        }
        continueAfterFailure = false
        // The dedicated device's photo library contains the exported form fixture.
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = verificationID
        app.launch()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
        let capture = app.buttons["Capture Screenshot Feedback"]
        XCTAssertTrue(reveal(capture, in: app))
        capture.tap()
        let picker = app.buttons["Choose App Screenshot"]
        XCTAssertTrue(reveal(picker, in: app))
        picker.tap()
        attach("System Photos picker containing the saved form image", app: app)
        // On the dedicated 14 Pro, the exported form is the upper-left thumbnail
        // below the system Private Access to Photos explanation.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.44)).tap()
        let imported = app.descendants(matching: .any)["build.feedback.screenshot"].firstMatch
        XCTAssertTrue(imported.waitForExistence(timeout: 10))
        XCTAssertEqual(imported.label, "App screenshot")
        XCTAssertEqual(imported.value as? String, "No marks")
        let image = try XCTUnwrap(imported.screenshot().image.cgImage)
        let recognition = VNRecognizeTextRequest()
        recognition.minimumTextHeight = 0.005
        try VNImageRequestHandler(cgImage: image).perform([recognition])
        let text = recognition.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ") ?? ""
        XCTAssertTrue(text.contains("42") && text.localizedCaseInsensitiveContains("Quantity"), "The actual form image must be imported.")
        attach("Actual form screenshot imported through Photos", app: app)
        app.buttons["Cancel"].tap()
    }

    func testSavedAnnotatedScreenshotWithVoiceOver() throws {
        XCTAssertTrue(UIAccessibility.isVoiceOverRunning, "Enable VoiceOver on the dedicated test device.")
        let app = try openWorkspace()
        let board = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Project Board")).firstMatch
        for _ in 0..<12 {
            if board.exists { break }
            app.swipeRight()
        }
        XCTAssertTrue(board.exists)
        board.tap()
        if !app.navigationBars["Project Board"].waitForExistence(timeout: 2) { board.doubleTap() }
        XCTAssertTrue(app.navigationBars["Project Board"].waitForExistence(timeout: 10))
        let feedback = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Quote the exact underlined value")).firstMatch
        for _ in 0..<24 {
            if feedback.exists { break }
            app.swipeRight()
        }
        XCTAssertTrue(feedback.exists)
        feedback.tap()
        let attachment = app.images["Annotated screenshot"]
        if !attachment.waitForExistence(timeout: 2) { feedback.doubleTap() }
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
        app.swipeRight()
        attach("VoiceOver focus in saved screenshot feedback", app: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
        let back = app.navigationBars.buttons.firstMatch
        back.tap()
        if !app.navigationBars["Project Board"].waitForExistence(timeout: 2) { back.doubleTap() }
        XCTAssertTrue(app.navigationBars["Project Board"].waitForExistence(timeout: 10))
        let capture = app.buttons["Capture Feedback"]
        for _ in 0..<16 {
            if capture.exists { break }
            app.swipeLeft()
        }
        XCTAssertTrue(capture.exists)
        capture.tap()
        if !app.navigationBars["Capture Feedback"].waitForExistence(timeout: 2) { capture.doubleTap() }
        XCTAssertTrue(app.navigationBars["Capture Feedback"].waitForExistence(timeout: 10))
        let screenshot = app.descendants(matching: .any)["build.feedback.screenshot"].firstMatch
        XCTAssertTrue(screenshot.waitForExistence(timeout: 10))
        XCTAssertEqual(screenshot.label, "App screenshot")
        XCTAssertEqual(screenshot.value as? String, "No marks")
        app.swipeRight()
        attach("VoiceOver feedback composer with actual screenshot", app: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
    }

    private func openWorkspace(allowCodex: Bool = false) throws -> XCUIApplication {
        guard let verificationID = ProcessInfo.processInfo.environment["GITKITTIE_WORKSPACE_VERIFICATION_ID"] else {
            throw XCTSkip("Provide the isolated normal form project and its actual test screenshot.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = verificationID
        app.launchEnvironment["GITKITTIE_BUILD_FEEDBACK_SCREENSHOT_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 20))
        if allowCodex {
            let setup = app.buttons["Project Setup"]
            XCTAssertTrue(setup.waitForExistence(timeout: 10))
            setup.tap()
            app.buttons["Accounts"].tap()
            app.buttons["ChatGPT"].tap()
            let allow = app.buttons["Allow Codex Data Sharing"]
            if allow.exists { allow.tap() }
            app.navigationBars["ChatGPT"].buttons.element(boundBy: 0).tap()
            app.buttons["Done"].tap()
        }
        return app
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, reverse: Bool = false) -> Bool {
        for _ in 0..<16 {
            if element.exists && element.isHittable { return true }
            // Scroll using the outer margin so the image's drag gesture cannot draw a mark.
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: reverse ? 0.25 : 0.72))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: reverse ? 0.72 : 0.25))
            start.press(forDuration: 0, thenDragTo: end)
        }
        return element.exists && element.isHittable
    }

    private func attach(_ title: String, app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = title
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}

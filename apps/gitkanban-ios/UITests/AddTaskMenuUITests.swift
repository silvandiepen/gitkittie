import XCTest

/// The Add buttons offer New Task and Quick Create (GITKITTIE-142, GITKITTIE-150), and Quick
/// Create takes images and a spoken (dictated) description (GITKITTIE-140, GITKITTIE-143).
/// Runs on the offline demo board.
final class AddTaskMenuUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["GITKANBAN_DEMO"] = "1"
        app.launch()
        return app
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTheToolbarPlusOffersNewTaskAndQuickCreateOnTouchAndHold() throws {
        let app = launch()
        let plus = app.buttons["newTaskButton"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.press(forDuration: 1.0)
        let quick = app.buttons["addMenuQuickCreate"].firstMatch
        XCTAssertTrue(quick.waitForExistence(timeout: 5), "the menu offers Quick Create.\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["addMenuNewTask"].firstMatch.exists, "and New Task")
        shot("add-menu-toolbar")
        quick.tap()
        XCTAssertTrue(app.textViews["quickCreateInput"].firstMatch.waitForExistence(timeout: 10), "Quick Create opens")
        XCTAssertTrue(app.buttons["quickCreateAddImages"].firstMatch.exists, "with a way to add images")
        XCTAssertTrue(app.buttons["quickCreateDictate"].firstMatch.exists, "and a dictation button")
        shot("quick-create-empty")
    }

    func testATapOnThePlusStillStartsANewTask() throws {
        let app = launch()
        let plus = app.buttons["newTaskButton"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        _ = app.textFields["Title"].firstMatch.waitForExistence(timeout: 10)
        shot("after-tap-on-plus")
        XCTAssertTrue(app.buttons["newTaskAddImages"].firstMatch.waitForExistence(timeout: 10) || app.textFields["Title"].firstMatch.waitForExistence(timeout: 10),
                      "the New Task form opens.\n\(app.debugDescription)")
    }

    func testTheAddButtonAtTheBottomOfALaneOffersBoth() throws {
        let app = launch()
        let add = app.buttons["laneAddTask"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        var swipes = 0
        while !add.isHittable && swipes < 4 { app.swipeUp(); swipes += 1 }
        add.tap()
        XCTAssertTrue(app.buttons["addMenuNewTask"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["addMenuQuickCreate"].firstMatch.exists)
        shot("add-menu-lane")
        app.buttons["addMenuNewTask"].firstMatch.tap()
        XCTAssertTrue(app.textFields["Title"].firstMatch.waitForExistence(timeout: 10), "New Task opens the form")
    }

    func testQuickCreateTakesAnImageFromThePhotoLibrary() throws {
        let app = launch()
        let plus = app.buttons["newTaskButton"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.press(forDuration: 1.0)
        let quick = app.buttons["addMenuQuickCreate"].firstMatch
        XCTAssertTrue(quick.waitForExistence(timeout: 5))
        quick.tap()
        let addImages = app.buttons["quickCreateAddImages"].firstMatch
        XCTAssertTrue(addImages.waitForExistence(timeout: 10))
        addImages.tap()
        // The system photo picker runs out of process: tap the first picture and confirm by position.
        XCTAssertTrue(app.staticTexts["Select Photos"].firstMatch.waitForExistence(timeout: 15), "The photo picker opens.\n\(app.debugDescription)")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.44)).tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.155)).tap()
        XCTAssertTrue(app.buttons["Remove image"].firstMatch.waitForExistence(timeout: 15), "The picked image shows in Quick Create.\n\(app.debugDescription)")
        // An image alone is enough to generate.
        XCTAssertTrue(app.buttons["quickCreateGenerate"].firstMatch.isEnabled)
        shot("quick-create-with-image")
    }
}

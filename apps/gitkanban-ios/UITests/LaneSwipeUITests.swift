import XCTest

/// The lanes view and the task detail on iPhone: swiping a task to the next lane (GITKITTIE-144),
/// created and updated dates on the cards (145), the sticky header in the task detail (147), the
/// view switch floating over the tasks (148) and the favourites section on the home list (153).
/// Needs the boards of `scripts/seed-polish-fixture.sh <simulator-udid>` (the app has to be
/// installed and launched once first); without them the Pets row is missing and these tests skip.
final class LaneSwipeUITests: XCTestCase {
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

    private func openPets() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-gitkanban.activeRepo", ""]  // start on the home list, not in the board the last test opened
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Pets'")).firstMatch
        guard row.waitForExistence(timeout: 15) else {
            throw XCTSkip("No Pets board: run scripts/seed-polish-fixture.sh first")
        }
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        row.tap()
        XCTAssertTrue(app.buttons["viewModeButton"].waitForExistence(timeout: 15), "The board is open.\n\(app.debugDescription)")
        return app
    }

    private func laneHeader(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(name), ")).firstMatch
    }

    func testSwipingATaskLeftMovesItToTheNextLaneAndRightBringsItBack() throws {
        let app = try openPets()
        let todo = laneHeader(app, "To do"), doing = laneHeader(app, "In Progress")
        XCTAssertTrue(todo.waitForExistence(timeout: 10))
        XCTAssertTrue(todo.label.hasPrefix("To do, 4 tasks"), todo.label)
        XCTAssertTrue(doing.label.hasPrefix("In Progress, 3 tasks"), doing.label)
        // Created and updated dates on each task.
        XCTAssertTrue(app.staticTexts.matching(identifier: "taskDates").firstMatch.waitForExistence(timeout: 5))
        shot(app, "lanes")

        let title = app.staticTexts["Pets task 1"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let start = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -260, dy: 0)))

        let moved = NSPredicate(format: "label BEGINSWITH 'In Progress, 4 tasks'")
        expectation(for: moved, evaluatedWith: doing)
        waitForExpectations(timeout: 15)
        XCTAssertTrue(laneHeader(app, "To do").label.hasPrefix("To do, 3 tasks"), laneHeader(app, "To do").label)
        shot(app, "lanes-after-swipe-left")

        // Back: the same task, swiped right from In Progress.
        let again = app.staticTexts["Pets task 1"]
        XCTAssertTrue(again.waitForExistence(timeout: 5))
        let from = again.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 260, dy: 0)))
        expectation(for: NSPredicate(format: "label BEGINSWITH 'To do, 4 tasks'"), evaluatedWith: laneHeader(app, "To do"))
        waitForExpectations(timeout: 15)
    }

    func testAShortSwipeLeavesTheTaskWhereItIs() throws {
        let app = try openPets()
        let todo = laneHeader(app, "To do")
        XCTAssertTrue(todo.waitForExistence(timeout: 10))
        let before = todo.label
        let title = app.staticTexts["Pets task 3"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let start = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -40, dy: 0)))
        sleep(2)
        XCTAssertEqual(laneHeader(app, "To do").label, before)
    }

    func testTheViewSwitchFloatsOverTheTasksAndTheHeaderStaysWhileScrolling() throws {
        let app = try openPets()
        XCTAssertTrue(app.buttons["viewModeButton"].exists)
        // The first task sits right under the switch, not below a band of its own.
        XCTAssertLessThan(app.staticTexts["Pets task 1"].frame.minY, app.buttons["viewModeButton"].frame.maxY + 140)
        shot(app, "switch-floating")

        // Task 2 has a long title and description.
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Make the share sheet'")).firstMatch.tap()
        let header = app.otherElements["taskStickyHeader"]
        XCTAssertTrue(header.waitForExistence(timeout: 10), app.debugDescription)
        let top = header.frame.minY
        shot(app, "task-detail-top")
        app.swipeUp(velocity: .fast)
        app.swipeUp(velocity: .fast)
        XCTAssertEqual(header.frame.minY, top, accuracy: 1, "the header stays at the top while the task scrolls")
        XCTAssertTrue(header.isHittable)
        shot(app, "task-detail-scrolled")
    }

    func testFavouritesAreAtTheTopOfTheList() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-gitkanban.activeRepo", ""]  // start on the home list, not in the board the last test opened
        app.launch()
        guard app.buttons["homeAllTasksRow"].waitForExistence(timeout: 15) else { throw XCTSkip("No boards: run scripts/seed-polish-fixture.sh first") }
        let favorites = app.otherElements["homeFavorites"]
        guard favorites.waitForExistence(timeout: 3) else {
            throw XCTSkip("No favourites: run scripts/seed-polish-fixture.sh <udid> --favorite Auno --favorite Pets")
        }
        let auno = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Auno'")).firstMatch
        let amesh = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Amesh'")).firstMatch
        XCTAssertTrue(auno.exists && amesh.exists)
        XCTAssertLessThan(auno.frame.minY, amesh.frame.minY, "a favourite is above a board that is not one, though it sorts later")
        shot(app, "home-favorites")
    }
}

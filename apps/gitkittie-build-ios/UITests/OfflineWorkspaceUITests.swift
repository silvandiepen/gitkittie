import XCTest

final class OfflineWorkspaceUITests: XCTestCase {
    func testOfflineWorkspaceWithAppAlreadyRunning() throws {
        guard ProcessInfo.processInfo.environment["GITKITTIE_BUILD_RUN_OFFLINE_UI_TEST"] == "1" else {
            throw XCTSkip("Run this test explicitly on a wired physical iPhone with network access restored afterward.")
        }
        let app = XCUIApplication()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let airplane = springboard.buttons["airplane-button"]
        let wifi = springboard.buttons["wifi-button"]
        let interruption = addUIInterruptionMonitor(withDescription: "Dismiss nearby accessory setup") { alert in
            if alert.textViews.matching(NSPredicate(format: "label == %@", "AirTag")).firstMatch.exists && alert.buttons["Close"].exists {
                alert.buttons["Close"].tap()
                return true
            }
            return false
        }
        defer { removeUIInterruptionMonitor(interruption) }

        func openControlCenter() -> Bool {
            if airplane.exists && airplane.isHittable { return true }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.01))
                .press(forDuration: 0, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.70)))
            return airplane.waitForExistence(timeout: 8) && wifi.exists
        }

        func closeControlCenter() {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99))
                .press(forDuration: 0, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)))
        }

        func waitForValue(_ button: XCUIElement, _ value: String, seconds: TimeInterval = 8) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: button)], timeout: seconds) == .completed
        }

        func wifiState() -> String? {
            let matches = springboard.descendants(matching: .any).matching(identifier: "wifi-button").allElementsBoundByIndex
            return matches.compactMap { $0.value as? String }.first { $0 == "On" || $0 == "Off" }
        }

        app.launchArguments = ["--check-offline-workflow"]
        app.launch()
        let ready = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Ready. Turn on Airplane Mode")).firstMatch
        guard ready.waitForExistence(timeout: 30), openControlCenter(), airplane.value as? String == "Off", wifiState() == "On" else {
            XCTFail("The already-running app and original online Control Center state could not be verified.")
            return
        }
        var restored = false
        var wentOffline = false
        defer {
            if !restored && openControlCenter() {
                if airplane.value as? String == "On" { airplane.tap(); _ = waitForValue(airplane, "Off") }
                if wifiState() == "Off" { wifi.tap() }
                closeControlCenter()
            }
        }
        airplane.tap()
        if waitForValue(airplane, "On") {
            if wifiState() == "On" { wifi.tap() }
            closeControlCenter()
            let offline = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Offline project edits and GitHub credential recovery passed")).firstMatch
            wentOffline = offline.waitForExistence(timeout: 50)
        }
        if openControlCenter() {
            if airplane.value as? String == "On" { airplane.tap() }
            let airplaneRestored = waitForValue(airplane, "Off")
            if wifiState() == "Off" { wifi.tap() }
            let wifiExpected = NSPredicate { _, _ in wifiState() == "On" }
            let wifiRestored = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: wifiExpected, object: nil)], timeout: 10) == .completed
            restored = airplaneRestored && wifiRestored
            closeControlCenter()
        }
        XCTAssertTrue(restored, "The original Airplane Mode and Wi-Fi state must be restored.")
        XCTAssertTrue(wentOffline, "The running app did not report successful offline workspace recovery.")
        let final = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Offline workspace edits and project isolation passed")).firstMatch
        XCTAssertTrue(final.waitForExistence(timeout: 45), "The app did not verify its saved GitHub account after reconnecting.")
    }
}

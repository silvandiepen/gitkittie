import Foundation
import XCTest

/// The Add Account sheet, filled in the one way every UI test adds its account (GKM-086): Other
/// IMAP, pointed at the local test server, with TLS for sending.
///
/// The server fields come prefilled (the ports with 993 and 587), so each one is replaced and then
/// read back. A tap that leaves the cursor before the old text makes the deletes remove nothing,
/// and `3993` typed there turns 993 into `3993993`; the check then fails on the server's port. So
/// a field is only done when it reads exactly what was typed.
@MainActor
struct AddAccountForm {
    let app: XCUIApplication
    /// Where the screenshot of a failure goes.
    let test: XCTestCase

    /// From the Add Account button (the empty list's, or on iPad the sidebar's) to the account
    /// saved and the sheet gone.
    func add(_ user: LocalMailServer.User, on server: LocalMailServer) {
        let add = app.buttons.matching(identifier: "addAccountButton").firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 20), "Add Account is offered")
        add.tap()
        fillIn(user, on: server)
        confirm()
    }

    /// Other IMAP, pointed at the local server; the sheet is left open.
    func fillIn(_ user: LocalMailServer.User, on server: LocalMailServer) {
        reportPreviousRunKilled()
        step("start")
        step("provider")
        let picker = app.segmentedControls["providerPicker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.buttons["Other IMAP"].tap()
        step("address")
        type(user.address, into: app.textFields["addressField"])
        step("password")
        type(user.password, into: app.secureTextFields["passwordField"])
        // When the password field scrolls away, iOS may offer to save it.
        for (field, value) in [("imapHostField", "localhost"), ("imapPortField", String(server.imapsPort)),
                               ("smtpHostField", "localhost"), ("smtpPortField", String(server.smtpsPort))] {
            declineSavePassword(wait: 1)
            step(field)
            replace(app.textFields[field], with: value)
        }
        declineSavePassword(wait: 1)
        chooseTLS()
    }

    /// Add: verified against both servers, saved, syncing, and the sheet goes away. iOS may
    /// offer to save the password meanwhile, over the sheet, where it holds the sheet open until
    /// it is answered; the test declines.
    func confirm() {
        step("confirm")
        hideKeyboard()
        app.buttons["addAccountConfirm"].tap()
        let added = waitFor(timeout: 60) {
            declineSavePassword(wait: 0.5)
            return !app.textFields["addressField"].exists
        }
        if !added {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")-account-not-added"
            shot.lifetime = .keepAlways
            test.add(shot)
        }
        step("done (added: \(added))")
        XCTAssertTrue(added, "the account was not added: \(errorText())")
    }

    /// iOS may offer to save the test password in Passwords; the test never does.
    func declineSavePassword(wait: TimeInterval = 3) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for owner in [app, springboard] {
            let notNow = owner.buttons["Not Now"]
            guard notNow.waitForExistence(timeout: wait) else { continue }
            // At the largest text sizes the offer is taller than the screen and Not Now starts
            // below it: scroll the offer up first.
            for _ in 0..<3 where !notNow.isHittable { owner.staticTexts["Save Password?"].firstMatch.swipeUp() }
            notNow.tap()
            return
        }
    }

    /// The number pad has no Return: Done above the keyboard puts it away (GKM-061).
    func hideKeyboard() {
        let done = app.buttons["keyboardDone"]
        if app.keyboards.firstMatch.exists, done.exists, done.isHittable { done.tap() }
    }

    // MARK: Fields

    private func type(_ text: String, into field: XCUIElement) {
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // At the largest text sizes the keyboard of the field before can cover this one.
        hideKeyboard()
        field.tap()
        field.typeText(text)
    }

    /// Replaces a prefilled field's text and reads it back; a try that left anything else in it
    /// (the cursor before the old text, a tap that missed) is done again from a new position.
    private func replace(_ field: XCUIElement, with text: String) {
        // On iPad the account form is a sheet, and the server fields start below its fold.
        for _ in 0..<4 where !field.exists { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        var reads = ""
        for _ in 0..<4 {
            guard focusAtEnd(field) else { continue }
            let current = field.value as? String ?? ""
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2))
            field.typeText(text)
            reads = field.value as? String ?? ""
            if reads == text { return }
            app.swipeDown(velocity: .slow)
        }
        XCTFail("\(field.identifier) reads \"\(reads)\", not \"\(text)\"")
    }

    /// Taps the end of the field until it has the keyboard. At the largest text sizes the
    /// keyboard of the field before, or the sheet's bar, can cover it: the keyboard is put away
    /// and the form scrolled between tries.
    private func focusAtEnd(_ field: XCUIElement) -> Bool {
        for _ in 0..<4 {
            hideKeyboard()
            if !field.isHittable { app.swipeUp(velocity: .slow) }
            if field.frame.height > 60 {
                // Wrapped: the text sits at the bottom right. Focus first, then tap its end.
                field.tap()
                field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.85)).tap()
            } else {
                // The fields are trailing-aligned: tap the right end so the cursor lands after
                // the old text.
                field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
            }
            if (field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false { return true }
            app.swipeDown(velocity: .slow)
        }
        return false
    }

    /// Chooses TLS in the Security menu and reads it back. The menu's items exist, and report
    /// hittable, while it is still opening; a tap then is dropped and the menu stays open with
    /// STARTTLS ticked (GKM-114, the CI screenshot). So the tap waits for the menu to stop moving,
    /// and a choice that did not take is made once more; a second miss fails with both readings.
    private func chooseTLS() {
        step("choose TLS")
        hideKeyboard()
        let picker = app.buttons["smtpSecurityPicker"]
        for _ in 0..<6 where !(picker.exists && picker.isHittable) { app.swipeUp() }
        var readings: [String] = []
        for attempt in 1...2 {
            if !app.buttons["TLS"].exists { picker.tap() }
            guard let tls = settledMenuItem("TLS") else {
                // Never settled: close what is open and open it again on the next attempt.
                readings.append("attempt \(attempt): the menu never offered a settled TLS item, picker reads \(picker.label)")
                dismissMenu()
                continue
            }
            tls.tap()
            let chosen = waitFor(timeout: 5) { Self.readsTLS(picker.label) && !app.buttons["TLS"].exists }
            readings.append("attempt \(attempt): picker reads \(picker.label), menu \(app.buttons["TLS"].exists ? "still open" : "closed")")
            if chosen { return }
            dismissMenu()
        }
        attachScreenshot("security-not-tls")
        XCTFail("Security is not TLS after two tries (\(readings.joined(separator: "; ")))")
    }

    private static func readsTLS(_ label: String) -> Bool { label.hasSuffix("TLS") && !label.hasSuffix("STARTTLS") }

    /// The menu item once it is hittable and its frame has not changed between two looks, so the
    /// menu has stopped opening; nil when that does not happen in 10 seconds.
    private func settledMenuItem(_ name: String) -> XCUIElement? {
        let item = app.buttons[name]
        var last = CGRect.null
        let settled = waitFor(timeout: 10) {
            guard item.exists, item.isHittable else { last = .null; return false }
            let frame = item.frame
            defer { last = frame }
            return frame == last
        }
        return settled ? item : nil
    }

    /// A menu left open is closed by a tap on its picker's row label, outside the menu.
    private func dismissMenu() {
        guard app.buttons["TLS"].exists else { return }
        app.staticTexts["Servers"].firstMatch.tap()
        _ = app.buttons["TLS"].waitForNonExistence(timeout: 3)
    }

    private func attachScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")-\(name)"
        shot.lifetime = .keepAlways
        test.add(shot)
    }

    // MARK: Breadcrumbs

    /// "Test crashed with signal kill" leaves nothing behind (GKM-092): the runner is gone with
    /// whatever it knew. So each step is appended to a file, with the runner's memory, and the
    /// next add-account in the same run (the runner is relaunched into the same container)
    /// attaches the file when its last line is not "done": that is what was running when it died.
    private static let breadcrumbFile = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("gkm-add-account-steps.log")

    private func step(_ name: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(test.name) \(name) runner-footprint=\(Self.footprintMB()) MB\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: Self.breadcrumbFile) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: Self.breadcrumbFile)
        }
    }

    private func reportPreviousRunKilled() {
        defer { try? FileManager.default.removeItem(at: Self.breadcrumbFile) }
        guard let log = try? String(contentsOf: Self.breadcrumbFile, encoding: .utf8),
              let last = log.split(separator: "\n").last, !last.contains(" done") else { return }
        let note = XCTAttachment(string: "The previous add-account did not finish; it was running:\n\(log)")
        note.name = "previous-add-account-did-not-finish"
        note.lifetime = .keepAlways
        test.add(note)
    }

    /// The runner's own physical footprint in MB (the app's is not readable from the runner).
    private static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    private func errorText() -> String {
        let error = app.descendants(matching: .any).matching(identifier: "accountError").firstMatch
        return error.exists ? error.label : "no error shown"
    }

    private func waitFor(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return condition()
    }
}

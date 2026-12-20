import XCTest

/// Opt-in physical-device preparation, using the system's voice asset UI.
/// This test never runs as part of the ordinary test suite.
final class VoiceAssetPreparationUITests: XCTestCase {
    func testInspectEnglishVoices() throws {
        guard ProcessInfo.processInfo.environment["GITKITTIE_PREPARE_VOICE_ASSET"] == "1" else {
            throw XCTSkip("Voice asset preparation is expressly opt-in.")
        }
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        for _ in 0..<8 {
            if settings.navigationBars["Settings"].exists || settings.navigationBars["Accessibility"].exists { break }
            if settings.navigationBars["Read & Speak"].exists || settings.navigationBars["Voices"].exists || settings.navigationBars["English"].exists { break }
            let back = settings.navigationBars.buttons.firstMatch
            if back.exists && back.isHittable { back.tap() }
            else { break }
        }
        if !settings.navigationBars["English"].exists {
            if !settings.navigationBars["Accessibility"].exists && !settings.navigationBars["Read & Speak"].exists && !settings.navigationBars["Voices"].exists {
                try openRow("Accessibility", settings: settings)
            }
            if !settings.navigationBars["Read & Speak"].exists && !settings.navigationBars["Voices"].exists {
                try openRow("Read & Speak", settings: settings)
            }
            if !settings.navigationBars["Voices"].exists { try openRow("Voices", settings: settings) }
            try openRow("English", settings: settings, prefix: true)
        }
        let selector = settings.buttons["SELECTED_VOICE"]
        XCTAssertTrue(selector.waitForExistence(timeout: 10))
        let originalVoice = selector.label
        print("SYSTEM_SELECTED_VOICE: \(originalVoice)")
        if ProcessInfo.processInfo.environment["GITKITTIE_VERIFY_PREVIOUS_SYSTEM_VOICE"] == "1" {
            XCTAssertEqual(originalVoice, "Voice, Siri Voice 2")
            return
        }
        selector.tap()
        if ProcessInfo.processInfo.environment["GITKITTIE_DOWNLOAD_PREMIUM_VOICE"] == "1" {
            let voice = settings.buttons["com.apple.voice.premium.en-US.Ava"]
            for _ in 0..<8 {
                if voice.exists && voice.isHittable { break }
                settings.swipeUp()
            }
            XCTAssertTrue(voice.exists && voice.isHittable, "Ava Premium must be present in the native English voice list.")
            let download = voice.buttons.matching(identifier: "icloud.and.arrow.down").firstMatch
            if download.exists {
                download.tap()
                print("PREMIUM_VOICE_DOWNLOAD_STARTED")
                let deadline = Date().addingTimeInterval(300)
                while Date() < deadline {
                    let progress = voice.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Downloading")).firstMatch
                    if !download.exists && !progress.exists && !voice.label.localizedCaseInsensitiveContains("MB") { break }
                    Thread.sleep(forTimeInterval: 3)
                }
            }
            settings.navigationBars.buttons["BackButton"].tap()
            XCTAssertTrue(selector.waitForExistence(timeout: 10))
            XCTAssertEqual(selector.label, originalVoice, "Downloading a voice should preserve the system's selected voice.")
        }
        let attachment = XCTAttachment(string: settings.debugDescription)
        attachment.name = "English voice list"
        attachment.lifetime = .keepAlways
        add(attachment)
        let screenshot = XCTAttachment(screenshot: settings.screenshot())
        screenshot.name = "English voice choices"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func openRow(_ label: String, settings: XCUIApplication, prefix: Bool = false) throws {
        let predicate = NSPredicate(format: prefix ? "label BEGINSWITH[c] %@" : "label == %@", label)
        let row = settings.descendants(matching: .any).matching(predicate).firstMatch
        for _ in 0..<6 {
            if row.exists && row.isHittable { row.tap(); return }
            settings.swipeDown()
        }
        for _ in 0..<20 {
            if row.exists && row.isHittable { row.tap(); return }
            settings.swipeUp()
        }
        XCTFail("Could not locate \(label) in the system voice settings.")
    }
}

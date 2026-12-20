import XCTest
import UIKit

final class GuidedSetupUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testVoiceOverAccountOnboarding() throws {
        XCTAssertTrue(UIAccessibility.isVoiceOverRunning, "Enable VoiceOver on the dedicated test iPhone before running this test.")
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let alert = system.alerts.firstMatch
            guard alert.exists else { break }
            let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            guard text.contains("VoiceOver"), text.contains("Notifications") else {
                XCTFail("Unexpected system alert interrupted the VoiceOver onboarding test.")
                return
            }
            let decline = try XCTUnwrap(alert.buttons.allElementsBoundByIndex.first { $0.label.contains("Allow") && $0.label != "Allow" })
            decline.tap()
            if alert.exists { decline.doubleTap() }
            XCTAssertTrue(alert.waitForNonExistence(timeout: 10))
        }
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        app.swipeRight()
        app.swipeRight()
        capture("VoiceOver focus in GitKittie Build introduction", in: app)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
        let next = app.buttons["Continue"]
        for title in ["ChatGPT", "Apple Account", "GitHub", "The Idea"] {
            XCTAssertTrue(next.waitForExistence(timeout: 10))
            next.tap()
            let navigation = app.navigationBars[title]
            if !navigation.waitForExistence(timeout: 2) { next.doubleTap() }
            XCTAssertTrue(navigation.waitForExistence(timeout: 10), "VoiceOver must be able to navigate to \(title).")
            app.swipeRight()
            capture("VoiceOver focus on \(title)", in: app)
            try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .hitRegion])
        }
    }

    func testOpenSourceNoticesFromOnboarding() {
        verifyOpenSourceNotice(name: "bech32", version: "0.9.1", excerpt: "Permission is hereby granted", revision: "d12513f1e376")
    }

    func testRecoveredUpstreamDependencyNotice() {
        verifyOpenSourceNotice(name: "allocative", version: "0.3.6", excerpt: "Apache License", revision: "fc41670cf9cf")
    }

    func testDependencyDeclarationWithoutSeparateNotice() {
        verifyOpenSourceNotice(name: "fxhash", version: "0.2.1", excerpt: "Copyright 2015 The Rust Project Developers", revision: "537570af68de")
    }

    private func verifyOpenSourceNotice(name: String, version: String, excerpt: String, revision: String) {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launch()
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        let licenses = app.buttons["Open Source Licenses"]
        XCTAssertTrue(reveal(licenses, in: app))
        licenses.tap()
        XCTAssertTrue(app.navigationBars["Open Source Licenses"].waitForExistence(timeout: 10))
        let llvm = app.buttons["LLVM"]
        XCTAssertTrue(reveal(llvm, in: app))
        llvm.tap()
        XCTAssertTrue(app.navigationBars["LLVM"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Apache License")).firstMatch.waitForExistence(timeout: 10))
        capture("Bundled LLVM license available offline in onboarding", in: app)
        app.navigationBars["LLVM"].buttons.element(boundBy: 0).tap()
        let dependencies = app.buttons["Codex Dependency Notices"]
        XCTAssertTrue(reveal(dependencies, in: app))
        dependencies.tap()
        XCTAssertTrue(app.navigationBars["Codex Dependencies"].waitForExistence(timeout: 10))
        let search = app.searchFields["Find a dependency"]
        if !search.exists { app.swipeDown() }
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText(name)
        let component = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "\(name) \(version)")).firstMatch
        XCTAssertTrue(component.waitForExistence(timeout: 10))
        component.tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
        let revisionLink = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Source revision " + revision)).firstMatch
        XCTAssertTrue(reveal(revisionLink, in: app))
        let notice = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", excerpt)).firstMatch
        XCTAssertTrue(reveal(notice, in: app))
        capture("Bundled Codex dependency source notice", in: app)
    }

    func testAccountPanelsAndIdeaDraftResume() { verifyAccountPanelsAndIdeaDraftResume(dark: false) }

    func testDarkAccountPanelsAndIdeaDraftResume() { verifyAccountPanelsAndIdeaDraftResume(dark: true) }

    func testAccessibilityTextSizeOnboarding() {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let next = app.buttons["Continue"]
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        capture("Introduction at largest accessibility text size", in: app)
        for title in ["ChatGPT", "Apple Account", "GitHub", "The Idea"] {
            XCTAssertTrue(next.isHittable)
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        }

        let idea = app.descendants(matching: .any)["build.onboarding.idea"].firstMatch
        XCTAssertTrue(idea.waitForExistence(timeout: 10))
        idea.tap()
        idea.typeText("A reading notebook")
        XCTAssertTrue(next.isHittable)
        tapNext(next)
        XCTAssertTrue(app.navigationBars["What It Does"].waitForExistence(timeout: 10))
        capture("Feature review at largest accessibility text size", in: app)
    }

    func testStarterKitChoicesAndDraftResume() {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launch()
        let next = app.buttons["Continue"]
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        for title in ["ChatGPT", "Apple Account", "GitHub", "The Idea"] {
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        }
        let idea = app.descendants(matching: .any)["build.onboarding.idea"].firstMatch
        idea.tap()
        idea.typeText("A checklist for packing my bag")
        let name = app.textFields["build.onboarding.name"]
        name.tap()
        name.typeText("Packing Checklist")
        for title in ["What It Does", "Architecture", "How It Looks", "Customize Appearance", "App Icon", "Review the Plan", "Starter Kit & Repository"] {
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        }
        let notebook = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value == %@", "Notebook", "SwiftUI for iPhone — Notebook")).firstMatch
        XCTAssertTrue(notebook.waitForExistence(timeout: 10))
        notebook.tap()
        let checklist = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "SwiftUI for iPhone — Checklist")).firstMatch
        XCTAssertTrue(checklist.waitForExistence(timeout: 10))
        checklist.tap()
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Starter Kit & Repository"].waitForExistence(timeout: 20))
        let restored = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value == %@", "Checklist", "SwiftUI for iPhone — Checklist")).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 10))
        capture("Checklist starter choice restored", in: app)
    }

    func testIndependentWorkspaceCreationAndExport() {
        verifyIndependentWorkspaceCreationAndExport(title: "Bundled Workspace Acceptance", ideaText: "A private notebook for testing the bundled compiler", chooseForm: false)
    }

    func testIndependentFormWorkspaceCreationAndExport() {
        verifyIndependentWorkspaceCreationAndExport(title: "Bundled Form Acceptance", ideaText: "A form with a name, quantity, switch and priority choice", chooseForm: true)
    }

    private func verifyIndependentWorkspaceCreationAndExport(title: String, ideaText: String, chooseForm: Bool) {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launch()
        let next = app.buttons["Continue"]
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        for title in ["ChatGPT", "Apple Account", "GitHub", "The Idea"] {
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        }
        let idea = app.descendants(matching: .any)["build.onboarding.idea"].firstMatch
        XCTAssertTrue(idea.waitForExistence(timeout: 10))
        idea.tap()
        idea.typeText(ideaText)
        let name = app.textFields["build.onboarding.name"]
        name.tap()
        name.typeText(title)
        for title in ["What It Does", "Architecture", "How It Looks", "Customize Appearance", "App Icon", "Review the Plan", "Starter Kit & Repository"] {
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        }
        let defaultTemplate = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Native Notebook", "Native Notebook")).firstMatch
        XCTAssertTrue(defaultTemplate.waitForExistence(timeout: 10))
        if chooseForm {
            defaultTemplate.tap()
            let form = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Native Form — bundled compiler (experimental)")).firstMatch
            XCTAssertTrue(form.waitForExistence(timeout: 10))
            form.tap()
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Native Form", "Native Form")).firstMatch.exists)
        }
        tapNext(app.buttons["Create Project"])
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 15))
        let build = app.buttons["Build Unsigned IPA"]
        XCTAssertTrue(reveal(build, in: app))
        build.tap()
        XCTAssertTrue(app.staticTexts["Build ready"].waitForExistence(timeout: 45))
        capture("Independent project built from normal workspace", in: app)
        app.navigationBars.buttons["Done"].tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["GitKittie Build"].waitForExistence(timeout: 15))
        let exportIPA = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Share SwiftUI Build IPA")).firstMatch
        XCTAssertTrue(reveal(exportIPA, in: app))
        let source = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "View and Edit Swift Source")).firstMatch
        XCTAssertTrue(reveal(source, in: app))
        source.tap()
        XCTAssertTrue(app.navigationBars["Project Files"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "IndependentProject.swift")).firstMatch.waitForExistence(timeout: 10))
        app.buttons["Prepare Source and Project ZIP"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Share Project ZIP")).firstMatch.waitForExistence(timeout: 15))
        capture("Independent workspace source and export restored", in: app)
    }

    func testCodexDataSharingPermission() {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launch()
        let privacy = app.buttons["Privacy and Data Use"]
        XCTAssertTrue(reveal(privacy, in: app))
        privacy.tap()
        XCTAssertTrue(app.navigationBars["Privacy and Data Use"].waitForExistence(timeout: 10))
        XCTAssertTrue(reveal(app.descendants(matching: .any)["ChatGPT data controls"].firstMatch, in: app))
        app.navigationBars["Privacy and Data Use"].buttons.element(boundBy: 0).tap()
        let next = app.buttons["Continue"]
        tapNext(next)
        XCTAssertTrue(app.navigationBars["ChatGPT"].waitForExistence(timeout: 10))
        let allow = app.buttons["Allow Codex Data Sharing"]
        let revoke = app.buttons["Stop Sharing with Codex"]
        XCTAssertTrue(reveal(allow, in: app))
        XCTAssertFalse(revoke.exists)
        allow.tap()
        XCTAssertTrue(revoke.waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["ChatGPT"].waitForExistence(timeout: 20))
        XCTAssertTrue(reveal(revoke, in: app))
        revoke.tap()
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        for title in ["Apple Account", "GitHub", "The Idea"] {
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            if title == "Apple Account" {
                let disconnect = app.buttons["Disconnect Apple Account"]
                if disconnect.exists {
                    XCTAssertTrue(reveal(disconnect, in: app))
                    disconnect.tap()
                    let cancel = app.alerts.buttons["Cancel"].firstMatch
                    XCTAssertTrue(cancel.waitForExistence(timeout: 10))
                    cancel.tap()
                    XCTAssertTrue(disconnect.waitForExistence(timeout: 10))
                    capture("Apple Account disconnect confirmation cancelled", in: app)
                }
            }
        }
        let talk = app.buttons["Talk Through Your Idea"]
        XCTAssertTrue(talk.waitForExistence(timeout: 10))
        XCTAssertFalse(talk.isEnabled, "Revoking consent must prevent using the connected Codex account.")
        capture("Codex blocked after permission is revoked", in: app)
    }

    func testTypedIdeaConversationWithCodex() {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launch()
        let next = app.buttons["Continue"]
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        for title in ["ChatGPT", "Apple Account", "GitHub", "The Idea"] {
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            if title == "ChatGPT" {
                let allow = app.buttons["Allow Codex Data Sharing"]
                XCTAssertTrue(reveal(allow, in: app))
                tapNext(allow)
            }
        }
        tapNext(app.buttons["Talk Through Your Idea"])
        XCTAssertTrue(app.navigationBars["Talk Through Your Idea"].waitForExistence(timeout: 10))
        let input = app.descendants(matching: .any)["build.idea.conversation.input"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("I want a packing list for a weekend trip with a blue notebook.")
        app.buttons["Send"].tap()
        let thinking = app.descendants(matching: .any)["build.idea.thinking"].firstMatch
        XCTAssertTrue(thinking.waitForNonExistence(timeout: 120), "The live Codex turn must finish.")
        let useIdea = app.buttons["Use This Idea"]
        XCTAssertTrue(reveal(useIdea, in: app), "The live Codex turn must return a summary.")
        capture("Typed idea conversation returned a live Codex summary", in: app)
        useIdea.tap()
        XCTAssertTrue(app.navigationBars["The Idea"].waitForExistence(timeout: 10))
        let idea = app.descendants(matching: .any)["build.onboarding.idea"].firstMatch
        let accepted = idea.value as? String ?? ""
        XCTAssertFalse(accepted.isEmpty)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["The Idea"].waitForExistence(timeout: 20))
        XCTAssertEqual(idea.value as? String, accepted)
    }

    func testHandsFreeIdeaConversation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        app.launch()
        let next = app.buttons["Continue"]
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        for title in ["ChatGPT", "Apple Account", "GitHub", "The Idea"] {
            tapNext(next)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            if title == "ChatGPT" {
                let allow = app.buttons["Allow Codex Data Sharing"]
                XCTAssertTrue(reveal(allow, in: app))
                tapNext(allow)
            }
        }
        let talk = app.buttons["Talk Through Your Idea"]
        tapNext(talk)
        XCTAssertTrue(app.navigationBars["Talk Through Your Idea"].waitForExistence(timeout: 10))
        if ProcessInfo.processInfo.environment["GITKITTIE_TEST_PREMIUM_PREVIEW"] == "1" {
            tapNext(app.buttons["Voice Settings"])
            XCTAssertTrue(app.navigationBars["Voice Settings"].waitForExistence(timeout: 10))
            let preview = app.buttons["Preview Voice"]
            XCTAssertTrue(preview.waitForExistence(timeout: 10))
            print("PREMIUM_VOICE_PREVIEW_READY")
            Thread.sleep(forTimeInterval: 3)
            tapNext(preview)
            let stop = app.buttons["Stop Preview"]
            XCTAssertTrue(stop.waitForExistence(timeout: 10))
            capture("Premium voice preview is speaking", in: app)
            XCTAssertTrue(preview.waitForExistence(timeout: 30))
            tapNext(app.buttons["Done"])
            XCTAssertTrue(app.navigationBars["Talk Through Your Idea"].waitForExistence(timeout: 10))
            return
        }
        let start = app.buttons["Start Hands-Free Conversation"]
        tapNext(start)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let ready = app.descendants(matching: .any)["build.idea.listening"].firstMatch
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            for target in [system, app] {
                let alert = target.alerts.firstMatch
                guard alert.exists else { continue }
                let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
                guard text.contains("GitKittie Build"),
                      text.localizedCaseInsensitiveContains("microphone") || text.localizedCaseInsensitiveContains("speech") else { continue }
                let permission = alert.buttons.allElementsBoundByIndex.first {
                    ["Allow", "OK"].contains($0.label)
                }
                try XCTUnwrap(permission).tap()
            }
            if ready.exists { break }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(ready.exists, "The microphone must enter its actual active listening state.")
        if ProcessInfo.processInfo.environment["GITKITTIE_TEST_ADVANCED_TRANSCRIBER"] == "1" {
            XCTAssertEqual(ready.value as? String, "On-device speech transcription")
        }
        if ProcessInfo.processInfo.environment["GITKITTIE_TEST_SPOKEN_IDEA"] == "1" {
            print("GITKITTIE_MICROPHONE_READY")
            let spoken = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "blue notebook")).firstMatch
            XCTAssertTrue(spoken.waitForExistence(timeout: 60), "The phone must receive the real spoken test phrase.")
            let speaking = app.descendants(matching: .any)["build.idea.speaking"].firstMatch
            XCTAssertTrue(speaking.waitForExistence(timeout: 120), "Codex must return a live reply and speak it.")
            XCTAssertTrue(ready.waitForExistence(timeout: 90), "The microphone must resume after the spoken reply.")
        }
        if ProcessInfo.processInfo.environment["GITKITTIE_TEST_TYPED_HANDS_FREE"] == "1" {
            let input = app.descendants(matching: .any)["build.idea.conversation.input"].firstMatch
            XCTAssertTrue(input.waitForExistence(timeout: 10))
            input.tap()
            input.typeText("I want a packing list for a weekend trip. Please give a short reply.")
            app.buttons["Send"].tap()
            let speaking = app.descendants(matching: .any)["build.idea.speaking"].firstMatch
            XCTAssertTrue(speaking.waitForExistence(timeout: 120), "The live Codex reply must be spoken by the phone.")
            capture("Hands-free conversation speaks the live Codex reply", in: app)
            XCTAssertTrue(ready.waitForExistence(timeout: 90), "Microphone capture must resume after the spoken reply finishes.")
            capture("Hands-free conversation resumed the microphone", in: app)
        }
        if ProcessInfo.processInfo.environment["GITKITTIE_TEST_MICROPHONE_DIAGNOSTIC"] == "1" {
            let failure = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Speech recognition stopped:")).firstMatch
            if failure.waitForExistence(timeout: 15) {
                capture("Speech recognition failure", in: app)
                XCTFail(failure.label)
                return
            }
            XCTAssertTrue(ready.waitForExistence(timeout: 5), "Hands-free listening must remain active after a silent recognition session ends.")
            capture("Hands-free listening remains active after silence", in: app)
        }
        let stop = app.buttons["Stop Hands-Free Conversation"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertFalse(ready.exists)
        capture("Hands-free conversation can stop without losing its summary", in: app)
        app.navigationBars.buttons["Close"].tap()
        XCTAssertTrue(app.navigationBars["The Idea"].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["The Idea"].waitForExistence(timeout: 20))
        if ProcessInfo.processInfo.environment["GITKITTIE_TEST_SPOKEN_IDEA"] == "1" ||
            ProcessInfo.processInfo.environment["GITKITTIE_TEST_TYPED_HANDS_FREE"] == "1" {
            XCTAssertTrue(app.buttons["Resume Idea Conversation"].waitForExistence(timeout: 10))
        }
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<25 {
            if element.exists && element.isHittable { return true }
            app.swipeUp()
        }
        for _ in 0..<25 {
            if element.exists && element.isHittable { return true }
            app.swipeDown()
        }
        return false
    }

    private func verifyAccountPanelsAndIdeaDraftResume(dark: Bool) {
        let app = XCUIApplication()
        app.launchEnvironment["GITKITTIE_BUILD_UI_DRAFT"] = UUID().uuidString
        if dark { app.launchEnvironment["GITKITTIE_BUILD_UI_DARK"] = "1" }
        app.launch()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = system.alerts.firstMatch
        if alert.exists {
            let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            if text.contains("Untrusted Developer") || (text.contains("GitKittie Build") && text.contains("Acceptance Notebook")) {
                alert.buttons["Cancel"].tap()
            }
        }

        let next = app.buttons["Continue"]
        XCTAssertTrue(app.staticTexts["From idea to iPhone app"].waitForExistence(timeout: 20))
        capture("Introduction", in: app)
        tapNext(next)
        XCTAssertTrue(app.navigationBars["ChatGPT"].waitForExistence(timeout: 10))
        capture("ChatGPT account", in: app)
        tapNext(next)
        XCTAssertTrue(app.navigationBars["Apple Account"].waitForExistence(timeout: 10))
        capture("Apple Account", in: app)
        tapNext(next)
        XCTAssertTrue(app.navigationBars["GitHub"].waitForExistence(timeout: 10))
        capture("GitHub account", in: app)
        tapNext(next)
        XCTAssertTrue(app.navigationBars["The Idea"].waitForExistence(timeout: 10))

        let idea = app.descendants(matching: .any)["build.onboarding.idea"].firstMatch
        XCTAssertTrue(idea.waitForExistence(timeout: 10))
        idea.tap()
        idea.typeText("A local notebook for reading on the train.")
        let name = app.textFields["build.onboarding.name"]
        name.tap()
        name.typeText("Reading Notebook")
        tapNext(next)
        XCTAssertTrue(app.navigationBars["What It Does"].waitForExistence(timeout: 10))
        capture("Features", in: app)
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["What It Does"].waitForExistence(timeout: 20), "The feature review should resume at the saved step.")
        app.buttons["Back"].tap()
        XCTAssertTrue(app.navigationBars["The Idea"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields["build.onboarding.name"].value as? String, "Reading Notebook")
        XCTAssertEqual(app.descendants(matching: .any)["build.onboarding.idea"].firstMatch.value as? String, "A local notebook for reading on the train.")
        XCTAssertTrue(app.buttons["dictateAppIdea"].exists)
        capture("Resumed idea", in: app)
    }

    func testContinueInstalledAppLaunch() {
        continueInstalledAppLaunch(argument: "--check-personal-runtime", appTitle: "Acceptance Notebook")
    }

    func testContinueChecklistAppLaunch() {
        continueInstalledAppLaunch(argument: "--check-checklist-runtime", appTitle: "Checklist Acceptance")
    }

    func testContinueIndependentChecklistLaunch() {
        continueInstalledAppLaunch(argument: "--check-independent-notebook-runtime", appTitle: "Independent Checklist")
    }

    private func continueInstalledAppLaunch(argument: String, appTitle: String) {
        let builder = XCUIApplication()
        builder.launchArguments = [argument]
        builder.launch()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deadline = Date().addingTimeInterval(35)
        while Date() < deadline {
            for app in [system, builder] {
                let alert = app.alerts.firstMatch
                guard alert.exists else { continue }
                let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
                let open = alert.buttons["Open"]
                if text.contains("GitKittie Build") && text.contains(appTitle) && open.exists {
                    capture("Opening the installed test app or returning its test result", in: app)
                    open.tap()
                } else if text.localizedCaseInsensitiveContains("developer") || text.localizedCaseInsensitiveContains("trust") {
                    capture("Developer trust requires the owner", in: app)
                    XCTFail("The installed app needs the owner's developer-trust approval.")
                    return
                }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        capture("After the installed-app launch request", in: builder)
    }

    private func tapNext(_ button: XCUIElement) {
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        let enabled = NSPredicate(format: "enabled == true")
        let expectation = XCTNSPredicateExpectation(predicate: enabled, object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 20), .completed)
        button.tap()
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

import Foundation
import GitKanbanKit
import GitKittieKit
import XCTest

final class CheckBrowserScriptTests: XCTestCase {
    func testWindowFrameAddsMeasuredBrowserChromeToViewport() throws {
        let size = try XCTUnwrap(CheckBrowserWindowSize(check: CheckSize(id: "phone", label: "Phone", width: 390, height: 844)))
        XCTAssertEqual(size.frameSize(chromeWidth: 16, chromeHeight: 82), CGSize(width: 406, height: 926))
        XCTAssertEqual(size.frameSize(chromeWidth: -2, chromeHeight: 0), CGSize(width: 390, height: 844))
    }

    func testUnboundedCheckHasNoExactBrowserWindowSize() {
        XCTAssertNil(CheckBrowserWindowSize(check: CheckSize(id: "default", label: "Default")))
        XCTAssertNil(CheckBrowserWindowSize(check: CheckSize(id: "partial", label: "Partial", width: 390)))
        XCTAssertNil(CheckBrowserWindowSize(check: CheckSize(id: "invalid", label: "Invalid", width: 0, height: 800)))
    }

    func testSafariScriptCreatesNewDocumentAndCorrectsForBrowserChrome() throws {
        let size = try XCTUnwrap(CheckBrowserWindowSize(check: CheckSize(id: "phone", label: "Phone", width: 390, height: 844)))
        let source = CheckBrowserScript.source(browser: .safari, url: URL(string: "https://example.com/a?x=1&y=2")!, size: size)
        XCTAssertTrue(source.contains("tell application \"Safari\""))
        XCTAssertTrue(source.contains("make new document with properties {URL:\"https://example.com/a?x=1&y=2\"}"))
        XCTAssertTrue(source.contains("do JavaScript"))
        XCTAssertTrue(source.contains("document.readyState"))
        XCTAssertTrue(source.contains("leftEdge + 390 + widthChrome"))
        XCTAssertTrue(source.contains("topEdge + 844 + heightChrome"))
        XCTAssertTrue(source.contains("repeat 5 times"))
    }

    func testChromeScriptEscapesAppleScriptStringAndUsesChromeWindowScripting() throws {
        let size = try XCTUnwrap(CheckBrowserWindowSize(check: CheckSize(id: "custom", label: "Custom", width: 1280, height: 800)))
        let source = CheckBrowserScript.source(browser: .chrome, url: URL(string: "https://example.com/?q=\"quoted\"")!, size: size)
        XCTAssertTrue(source.contains("tell application \"Google Chrome\""))
        XCTAssertTrue(source.contains("make new window"))
        XCTAssertTrue(source.contains("https://example.com/?q=%22quoted%22"))
        XCTAssertTrue(source.contains("execute active tab of front window javascript"))
        XCTAssertTrue(source.contains("leftEdge + 1280 + widthChrome"))
    }
}

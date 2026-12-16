import AppKit
import GitKanbanKit
import WebKit
import XCTest
@testable import GitKanban

/// An HTML review item rendered for real (a fixture like an agent's self-contained prototype):
/// inline script changes the page, a sibling script and stylesheet load, a file outside the
/// request folder does not, and links out never navigate the card.
@MainActor
final class ReviewWebPageRenderTests: XCTestCase {
    private var tmp: URL!

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gk-web-\(UUID().uuidString)", isDirectory: true)
        let folder = tmp.appendingPathComponent("request", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "window.sibling = 'loaded';".write(to: folder.appendingPathComponent("app.js"), atomically: true, encoding: .utf8)
        try "window.secret = 'leaked';".write(to: tmp.appendingPathComponent("secret.js"), atomically: true, encoding: .utf8)
        try """
        <!doctype html><html><head><style>#box{width:40px}</style><link rel="stylesheet" href="style.css">
        <script src="app.js"></script><script src="../secret.js"></script></head>
        <body><div id="box">before</div><a id="out" href="https://example.com/">out</a>
        <script>document.getElementById('box').textContent = 'after';
        document.getElementById('box').dataset.screen = ['home','play'][1];</script></body></html>
        """.write(to: folder.appendingPathComponent("prototype.html"), atomically: true, encoding: .utf8)
        try "#box{width:123px}".write(to: folder.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: tmp) }

    private func eval(_ webView: WKWebView, _ script: String) async -> Any? {
        await withCheckedContinuation { c in webView.evaluateJavaScript(script) { r, _ in c.resume(returning: r) } }
    }

    func testPageRendersItsScriptsAndSiblingsButNotFilesOutsideTheFolder() async throws {
        let folder = tmp.appendingPathComponent("request", isDirectory: true)
        let coordinator = ReviewWebPageCoordinator()
        let webView = ReviewWebPageCoordinator.makeWebView(coordinator: coordinator)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        defer { window.contentView = nil; window.close() }
        coordinator.load(ReviewWebPage(page: folder.appendingPathComponent("prototype.html"), root: folder), token: 0, in: webView)
        for _ in 0..<100 where webView.isLoading || webView.url == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let v46 = await eval(webView, "document.getElementById('box').textContent") as? String
        XCTAssertEqual(v46, "after")
        let v48 = await eval(webView, "document.getElementById('box').dataset.screen") as? String
        XCTAssertEqual(v48, "play")
        let v50 = await eval(webView, "window.sibling") as? String
        XCTAssertEqual(v50, "loaded")
        let v52 = await eval(webView, "getComputedStyle(document.getElementById('box')).width") as? String
        XCTAssertEqual(v52, "123px")
        let v54 = await eval(webView, "window.secret")
        XCTAssertNil(v54, "a file outside the request folder must not load")
        let v56 = await eval(webView, "window.localStorage ? 'ok' : 'none'") as? String
        XCTAssertEqual(v56, "ok")
    }

    /// The real 186 KB self-contained prototype of LOBBY-179, when this Mac has the board.
    func testARealSelfContainedPrototypeRenders() async throws {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Repositories/tasks/Lobby/review/LOBBY-179-lobby-family-experience-six-mockups-and-the-full-plan")
        let page = folder.appendingPathComponent("prototype.html")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: page.path), "no LOBBY-179 on this Mac")
        let coordinator = ReviewWebPageCoordinator()
        let webView = ReviewWebPageCoordinator.makeWebView(coordinator: coordinator)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        defer { window.contentView = nil; window.close() }
        coordinator.load(ReviewWebPage(page: page, root: folder), token: 0, in: webView)
        for _ in 0..<100 where webView.isLoading || webView.url == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 500_000_000)
        let length = await eval(webView, "document.body.innerText.length") as? Int
        XCTAssertGreaterThan(length ?? 0, 100)
        let buttons = await eval(webView, "document.querySelectorAll('button, [onclick]').length") as? Int
        XCTAssertGreaterThan(buttons ?? 0, 0)
    }
}

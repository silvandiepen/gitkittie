import Foundation
import GitKittieKit

/// The browser window's outer frame needed to obtain a page viewport at the check's CSS size.
public struct CheckBrowserWindowSize: Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init?(check: CheckSize) {
        guard let width = check.width, let height = check.height, width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
    }

    /// Add the measured browser chrome while preserving the page's exact viewport.
    public func frameSize(chromeWidth: Int, chromeHeight: Int) -> CGSize {
        CGSize(width: width + max(0, chromeWidth), height: height + max(0, chromeHeight))
    }
}

/// AppleScript source for opening a browser check at an exact CSS viewport.
/// The repeated correction uses outer-vs-inner dimensions so Safari/Chrome chrome is accounted for.
public enum CheckBrowserScript {
    public enum Browser: String, CaseIterable, Sendable {
        case safari = "Safari"
        case chrome = "Chrome"

        public var applicationName: String { self == .chrome ? "Google Chrome" : rawValue }
    }

    public static func source(browser: Browser, url: URL, size: CheckBrowserWindowSize) -> String {
        let escapedURL = url.absoluteString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let javascript = "window.outerWidth-window.innerWidth & ':' & (window.outerHeight-window.innerHeight)"
        let openWindow: String
        let readyState: String
        let measure: String
        switch browser {
        case .safari:
            openWindow = "make new document with properties {URL:\"\(escapedURL)\"}"
            readyState = "do JavaScript \"document.readyState\" in current tab of front window"
            measure = "do JavaScript \"\(javascript)\" in current tab of front window"
        case .chrome:
            openWindow = "make new window\nset URL of active tab of front window to \"\(escapedURL)\""
            readyState = "execute active tab of front window javascript \"document.readyState\""
            measure = "execute active tab of front window javascript \"\(javascript)\""
        }
        return """
        tell application "\(browser.applicationName)"
            activate
            \(openWindow)
            repeat 40 times
                if \(readyState) is "complete" then exit repeat
                delay 0.25
            end repeat
            repeat 5 times
                set currentBounds to bounds of front window
                set leftEdge to item 1 of currentBounds
                set topEdge to item 2 of currentBounds
                set chromeSize to \(measure)
                set AppleScript's text item delimiters to ":"
                set widthChrome to (item 1 of text items of chromeSize) as integer
                set heightChrome to (item 2 of text items of chromeSize) as integer
                set AppleScript's text item delimiters to ""
                set bounds of front window to {leftEdge, topEdge, leftEdge + \(size.width) + widthChrome, topEdge + \(size.height) + heightChrome}
                delay 0.15
            end repeat
        end tell
        """
    }
}

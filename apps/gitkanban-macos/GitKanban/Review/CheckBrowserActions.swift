import AppKit
import CoreServices
import GitKanbanKit
import GitKittieKit

/// The macOS boundary for discovering and controlling supported browsers.
@MainActor
enum CheckBrowserActions {
    static let safariID = "com.apple.Safari"
    static let chromeID = "com.google.Chrome"

    static func installed(_ browser: CheckBrowserScript.Browser) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID(browser)) != nil
    }

    static func defaultBrowser(for url: URL) -> CheckBrowserScript.Browser? {
        guard let scheme = url.scheme,
              let bundleID = LSCopyDefaultHandlerForURLScheme(scheme as CFString)?.takeRetainedValue() as String? else { return nil }
        switch bundleID {
        case safariID: return .safari
        case chromeID: return .chrome
        default: return nil
        }
    }

    static func open(_ browser: CheckBrowserScript.Browser, url: URL, size: CheckSize) async -> String? {
        guard let dimensions = CheckBrowserWindowSize(check: size) else {
            return "This check has no fixed viewport size to open in another browser."
        }
        guard installed(browser) else {
            return "\(browser.rawValue) is not installed on this Mac."
        }
        let source = CheckBrowserScript.source(browser: browser, url: url, size: dimensions)
        return await Task.detached(priority: .userInitiated) {
            let script = NSAppleScript(source: source)
            var error: NSDictionary?
            guard script?.executeAndReturnError(&error) != nil else {
                let number = (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue
                if number == -1743 {
                    return "Allow Tasks to control \(browser.rawValue) in System Settings ▸ Privacy & Security ▸ Automation, then try again."
                }
                let detail = error?[NSAppleScript.errorMessage] as? String
                return detail.map { "Could not open \(browser.rawValue): \($0)" } ?? "Could not open \(browser.rawValue)."
            }
            return nil
        }.value
    }

    private static func bundleID(_ browser: CheckBrowserScript.Browser) -> String {
        browser == .safari ? safariID : chromeID
    }
}

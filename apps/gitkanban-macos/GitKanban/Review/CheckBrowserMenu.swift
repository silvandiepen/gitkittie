import GitKanbanKit
import GitKittieKit
import SwiftUI

struct CheckBrowserMenu: View {
    let url: URL
    let sizes: [CheckSize]
    @State private var errorMessage: String?

    private var defaultBrowser: CheckBrowserScript.Browser? {
        CheckBrowserActions.defaultBrowser(for: url)
    }

    var body: some View {
        Menu {
            ForEach(CheckBrowserScript.Browser.allCases, id: \.rawValue) { browser in
                Menu("Open in \(browser.rawValue)") {
                    if !CheckBrowserActions.installed(browser) {
                        Text("\(browser.rawValue) is not installed")
                    } else {
                        ForEach(sizes.filter { CheckBrowserWindowSize(check: $0) != nil }) { size in
                            Button("Open in \(browser.rawValue) at \(size.label)") {
                                open(browser, size: size)
                            }
                        }
                    }
                }
            }
            if let defaultBrowser {
                Menu("Open in Default Browser") {
                    ForEach(sizes.filter { CheckBrowserWindowSize(check: $0) != nil }) { size in
                        Button("Open in Default Browser at \(size.label)") {
                            open(defaultBrowser, size: size)
                        }
                    }
                }
            } else {
                Text("Default browser isn’t Safari or Chrome. Choose Safari or Chrome above.")
            }
            if sizes.allSatisfy({ CheckBrowserWindowSize(check: $0) == nil }) {
                Text("This check has no fixed viewport size")
            }
            Divider()
            Text("The page follows the system color scheme. A site may override it with a query parameter.")
        } label: {
            Label("Open in Browser at Size", systemImage: "safari")
        }
        .help("Open a new Safari or Chrome window at the check's exact page viewport")
        .alert("Couldn’t open browser check", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func open(_ browser: CheckBrowserScript.Browser, size: CheckSize) {
        Task { errorMessage = await CheckBrowserActions.open(browser, url: url, size: size) }
    }
}

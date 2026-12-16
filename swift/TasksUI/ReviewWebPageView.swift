import GitKanbanKit
import GitKittieKit
import SwiftUI
import WebKit

/// An HTML file of a review (a sound board, a layout mock, a small prototype) shown as the page it
/// is, in place, with "Open Large" (a sheet on the Mac, full screen on iOS) and "View Source".
///
/// The file is loaded with `loadFileURL(_:allowingReadAccessTo:)`, scoped to the request's folder,
/// so the audio, images, CSS and JS beside it load and nothing outside the folder can be read
/// (`AppModel.webPage`). Agents write these pages: scripts run (prototypes need them) in a web
/// view with no stored data, and a link out opens in the default browser, not in the card
/// (`ReviewWebPolicy`).
struct ReviewWebPageView: View {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    let item: ReviewItem
    /// True when this is the opened (large) copy: no Open Large button, it has its own Done.
    var isLarge = false

    @State private var page: ReviewWebPage?
    @State private var failed = false
    @State private var showsSource = false
    @State private var showsLarge = false
    @State private var reloadToken = 0

    private var fileName: String { (item.file as NSString).lastPathComponent }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if showsSource {
                ReviewDocumentView(request: request, item: item)
            } else if let page {
                ReviewWebPageRepresentable(page: page, token: reloadToken)
                    .accessibilityIdentifier("reviewWebPage")
            } else if failed {
                Label("Can't open \(fileName)", systemImage: "globe.badge.chevron.backward")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            controls
        }
        .task(id: item.id) {
            failed = false
            page = await model.webPage(request, file: item.file)
            failed = page == nil
        }
        #if os(macOS)
        .sheet(isPresented: $showsLarge) { largeContent.frame(minWidth: 960, minHeight: 680) }
        #else
        .fullScreenCover(isPresented: $showsLarge) { largeContent }
        #endif
    }

    private var largeContent: some View {
        ReviewWebPageLarge(request: request, item: item) { showsLarge = false }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if !showsSource {
                Button { reloadToken += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload").accessibilityLabel("Reload")
            }
            Button { showsSource.toggle() } label: {
                Label(showsSource ? "View Page" : "View Source", systemImage: showsSource ? "globe" : "chevron.left.forwardslash.chevron.right")
                    .labelStyle(.titleAndIcon)
            }
            .accessibilityIdentifier("reviewWebPageSource")
            if !isLarge {
                Button { showsLarge = true } label: {
                    Label("Open Large", systemImage: "arrow.up.left.and.arrow.down.right").labelStyle(.titleAndIcon)
                }
                .accessibilityIdentifier("reviewWebPageOpenLarge")
            }
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(8)
    }
}

/// The opened page: the same view, with a Done button.
private struct ReviewWebPageLarge: View {
    let request: ReviewRequest
    let item: ReviewItem
    let dismiss: () -> Void

    var body: some View {
        ReviewWebPageView(request: request, item: item, isLarge: true)
            .overlay(alignment: .topLeading) {
                Button("Done", action: dismiss)
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                    .padding(8)
                    .accessibilityIdentifier("reviewWebPageDone")
            }
            .background(Color.white)
    }
}

// MARK: Web view

/// Builds the web view the same way on both platforms and decides every navigation.
@MainActor
final class ReviewWebPageCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    var root: URL?
    var loaded: URL?
    var token = 0

    static func makeWebView(coordinator: ReviewWebPageCoordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // Nothing the page stores (cookies, local storage) outlives it or reaches another page.
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Sound starts when the reviewer presses play, not when the page loads.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        #else
        webView.allowsLinkPreview = false
        #endif
        return webView
    }

    func load(_ page: ReviewWebPage, token: Int, in webView: WKWebView) {
        guard loaded != page.page || self.token != token else { return }
        loaded = page.page
        self.token = token
        root = page.root
        webView.loadFileURL(page.page, allowingReadAccessTo: page.root)
    }

    private func decide(_ action: WKNavigationAction) -> WKNavigationActionPolicy {
        guard let root else { return .cancel }
        let click = action.navigationType == .linkActivated || action.navigationType == .formSubmitted
        switch ReviewWebPolicy.decide(url: action.request.url, root: root,
                                      isMainFrame: action.targetFrame?.isMainFrame ?? true, isLinkClick: click) {
        case .allow: return .allow
        case .block: return .cancel
        case .openExternally:
            if let url = action.request.url { Self.open(url) }
            return .cancel
        }
    }

    static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(decide(navigationAction))
    }

    /// `window.open` / `target=_blank`: never a second web view; a web address goes to the browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
           ["http", "https", "mailto"].contains(scheme) {
            Self.open(url)
        }
        return nil
    }
}

#if os(macOS)
private struct ReviewWebPageRepresentable: NSViewRepresentable {
    let page: ReviewWebPage
    let token: Int
    func makeCoordinator() -> ReviewWebPageCoordinator { ReviewWebPageCoordinator() }
    func makeNSView(context: Context) -> WKWebView {
        let webView = ReviewWebPageCoordinator.makeWebView(coordinator: context.coordinator)
        context.coordinator.load(page, token: token, in: webView)
        return webView
    }
    func updateNSView(_ webView: WKWebView, context: Context) { context.coordinator.load(page, token: token, in: webView) }
}
#else
private struct ReviewWebPageRepresentable: UIViewRepresentable {
    let page: ReviewWebPage
    let token: Int
    func makeCoordinator() -> ReviewWebPageCoordinator { ReviewWebPageCoordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let webView = ReviewWebPageCoordinator.makeWebView(coordinator: context.coordinator)
        webView.isOpaque = false
        context.coordinator.load(page, token: token, in: webView)
        return webView
    }
    func updateUIView(_ webView: WKWebView, context: Context) { context.coordinator.load(page, token: token, in: webView) }
}
#endif

import SwiftUI

#if os(macOS)
import AppKit
import os

/// Makes the scroll bars of the views inside thin, light and auto-hiding, whatever the system setting is
/// ("Always" or a connected mouse make AppKit draw fat legacy scrollers that SwiftUI cannot restyle).
///
/// Usage: `.thinScrollers()` on any view. It restyles every `NSScrollView` (ScrollView, List, TextEditor, ...)
/// whose frame lies inside the modified view, including scroll views that appear later, so it can sit on a single
/// `ScrollView`, on a sidebar, or on a window's root view. Sheets and popovers are separate windows: modify their
/// content too. On iOS and iPadOS it does nothing, the system indicators are already thin there.
struct ThinScrollers: ViewModifier {
    // Indicators are hidden through SwiftUI itself. Restyling AppKit's scrollers behind SwiftUI's back (build 50-51)
    // fought SwiftUI, which put the legacy style back on every layout: the scroll bar appeared and disappeared and the
    // content shifted with it. Trackpad and mouse-wheel scrolling are unaffected.
    func body(content: Content) -> some View {
        content.scrollIndicators(.never)
    }
}

enum ThinScrollerStyle {
    static let log = Logger(subsystem: "app.hakobs.gitkittie.terminal", category: "ui")

    /// Overlay style, light knob (reads on the dark theme), mini size, auto-hiding, a little see-through.
    @MainActor static func apply(to scrollView: NSScrollView) {
        scrollView.scrollerStyle = .overlay
        scrollView.scrollerKnobStyle = .light
        scrollView.autohidesScrollers = true
        for scroller in [scrollView.verticalScroller, scrollView.horizontalScroller] {
            scroller?.controlSize = .mini
            scroller?.alphaValue = 0.65
        }
    }

    /// Restyles an `NSScroller` that is not part of an `NSScrollView`, such as the terminal emulator's own.
    @MainActor static func apply(to scroller: NSScroller) {
        scroller.scrollerStyle = .overlay
        scroller.knobStyle = .light
        scroller.controlSize = .mini
        scroller.alphaValue = 0.65
    }
}

private struct ThinScrollerFinder: NSViewRepresentable {
    func makeNSView(context: Context) -> ThinScrollerView { ThinScrollerView() }
    func updateNSView(_ view: ThinScrollerView, context: Context) { view.scheduleApply() }
}

private final class ThinScrollerView: NSView {
    private var observers: [NSObjectProtocol] = []
    private var lastApply = Date.distantPast
    private var pending = false
    private var lastReport: [String] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else { return }
        let center = NotificationCenter.default
        // Scroll views are created lazily as the UI changes, so look again after the window updates (throttled), and
        // when the system's scroller preference flips (AppKit then puts the legacy style back).
        observers.append(center.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleApply() }
        })
        observers.append(center.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleApply(force: true) }
        })
        scheduleApply(force: true)
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func scheduleApply(force: Bool = false) {
        guard !pending, force || Date().timeIntervalSince(lastApply) > 0.4 else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            self.lastApply = Date()
            self.restyle()
        }
    }

    private func restyle() {
        guard let window else { return }
        // The whole window, not just the modified view's frame: a sidebar List extends under the title bar (and lives in
        // its own hosting view of the split view), so its scroll view never lay "inside" the frame of the modifier's view.
        var found: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView { found.append(scroll) }
            view.subviews.forEach(visit)
        }
        if let top = window.contentView?.superview ?? window.contentView { visit(top) }
        for scroll in found
        where scroll.scrollerStyle != .overlay || scroll.scrollerKnobStyle != .light || scroll.verticalScroller?.controlSize != .mini {
            ThinScrollerStyle.apply(to: scroll)
        }
        let report = found.map { "\(type(of: $0)) style=\($0.scrollerStyle.rawValue) size=\($0.verticalScroller.map { String($0.controlSize.rawValue) } ?? "none")" }
        if report != lastReport {
            lastReport = report
            ThinScrollerStyle.log.debug("scroll views after apply: \(report.joined(separator: "; "), privacy: .public)")
        }
    }
}

extension View {
    /// Thin, light, auto-hiding scroll bars for every scroll view inside this view (macOS; no-op on iOS).
    func thinScrollers() -> some View { modifier(ThinScrollers()) }
}
#else
extension View {
    /// Thin, light, auto-hiding scroll bars for every scroll view inside this view (macOS; no-op on iOS).
    func thinScrollers() -> some View { self }
}
#endif

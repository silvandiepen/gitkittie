import AppKit
import GitKanbanKit
import GitKittieKit
import SwiftUI
import XCTest

/// Snapshot harness for the Mac app (GKT-022): `tools/snap tasks <scene>` runs this and prints the
/// PNGs. The app's real views (`RootView`, `ReviewImageComparison`) are hosted in windows placed far
/// outside every screen, over a real folder board read by the real `AppModel` (`SnapshotWorld`), and
/// drawn with `cacheDisplay`, which captures AppKit's real controls (text fields, pickers, buttons).
/// Nothing needs Screen Recording; storage is a temporary folder, no board is anything but a local folder.
/// Without `SNAP_OUT` the test writes to a temporary folder and does nothing else, so a plain
/// `xcodebuild test` is not slowed down: it only runs when `SNAP_RUN=1`.
@MainActor
final class MacSnapshotTests: XCTestCase {
    private var world: SnapWorld!
    private var windows: [NSWindow] = []
    private var written: [URL] = []

    /// A window that never moves onto a screen: titled windows are otherwise pulled back on one.
    private final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SNAP_RUN"] == "1", "Run through tools/snap")
        // No Dock icon, no focus taken, whatever the test process is.
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        world = try await SnapWorld.make()
    }

    override func tearDown() async throws {
        for window in windows { window.contentView = nil; window.contentViewController = nil; window.close() }
        windows = []
        world?.removeSceneDefaults()
        world?.cleanup()
    }

    func testSnapshots() async throws {
        let sizes = SnapConfig.macSizes.filter { SnapConfig.wants(size: $0.name) }
        for appearance in SnapConfig.appearances {
            let scheme: ColorScheme = appearance == "light" ? .light : .dark
            NSApplication.shared.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            for size in sizes {
                if SnapConfig.wants("board") { await mainWindow("board", nil, size, appearance, scheme) }
                if SnapConfig.wants("sidebar") { await mainWindow("sidebar", nil, size, appearance, scheme, crop: 240) }
                for (variant, focus) in [("", nil), ("long-names", "PETS-3-flow"), ("document", "PETS-5-plan"), ("comments", "PETS-1-site")] {
                    let name = variant.isEmpty ? nil : variant
                    guard SnapConfig.wants("review-list", variant: name) else { continue }
                    await mainWindow("review-list", name, size, appearance, scheme, reviews: true, focus: focus)
                }
                for variant in Self.viewerVariants where SnapConfig.wants("review-viewer", variant: variant.name) {
                    await viewer(variant, size, appearance, scheme)
                }
            }
        }
        print("SNAP-WRITTEN \(written.count)")
        XCTAssertFalse(written.isEmpty, "no scene matched SNAP_SCENES")
    }

    // MARK: Main window

    private func mainWindow(_ scene: String, _ variant: String?, _ size: SnapConfig.Size, _ appearance: String,
                            _ scheme: ColorScheme, reviews: Bool = false, focus: String? = nil, crop: CGFloat? = nil) async {
        let model = world.model
        model.isShowingReviews = reviews
        model.reviewsFocusRequest = focus.flatMap { world.request($0)?.ref }
        let defaults = world.defaults([AppearancePreference.key: appearance])
        let view = NSHostingView(rootView: RootView()
            .boardTransfer()
            .environment(model)
            .defaultAppStorage(defaults)
            .environment(\.controlActiveState, .key)
            .frame(minWidth: 900, minHeight: 600)
            .tint(Theme.accent)
            .background(Theme.window)
            .boardAccent(model, scheme: scheme)
            .preferredColorScheme(scheme))
        let window = host(view, size: NSSize(width: size.width, height: size.height),
                          style: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], scheme: scheme)
        window.toolbarStyle = .unified
        window.backgroundColor = NSColor(Theme.window)
        await settle(window, seconds: 2.5)
        if ProcessInfo.processInfo.environment["SNAP_DUMP"] == "1" { dump(window.contentView?.superview ?? window.contentView, depth: 0) }
        save(window, scene, variant, size.name, appearance, crop: crop)
        close(window)
        model.isShowingReviews = false
    }

    // MARK: The enlarged review viewer

    struct ViewerVariant {
        let name: String
        var item = "badge"
        var panel = true
        var mode = ""
        var draws = false
        var types = false
    }

    static let viewerVariants = [
        ViewerVariant(name: "panel-open"),
        ViewerVariant(name: "panel-closed", panel: false),
        ViewerVariant(name: "markup", draws: true),
        ViewerVariant(name: "markup-panel-closed", panel: false, draws: true),
        ViewerVariant(name: "held", item: SnapWorld.longItem),
        ViewerVariant(name: "toggle", mode: "Toggle"),
        ViewerVariant(name: "side-by-side", mode: "Side by Side"),
        ViewerVariant(name: "overlay", mode: "Overlay"),
        ViewerVariant(name: "wipe", mode: "Wipe"),
        ViewerVariant(name: "side-by-side-typed", mode: "Side by Side", types: true),
        ViewerVariant(name: "side-by-side-typed-closed", panel: false, mode: "Side by Side", types: true),
        ViewerVariant(name: "toggle-typed-closed", panel: false, mode: "Toggle", types: true),
    ]

    private func viewer(_ variant: ViewerVariant, _ size: SnapConfig.Size, _ appearance: String, _ scheme: ColorScheme) async {
        guard let request = world.request("PETS-1-site"),
              let item = request.items.first(where: { $0.id == variant.item }) else {
            XCTFail("the fixture request or its item is missing"); return
        }
        let pair = ReviewImagePair(before: item.before, after: item.file,
                                   afterLabel: item.before == nil ? item.id : "After", itemID: item.id)
        let defaults = world.defaults(["reviewImageContextOpen": variant.panel, "reviewComparisonMode": variant.mode,
                                       AppearancePreference.key: appearance])
        let hosting = NSHostingController(rootView: ReviewImageComparison(request: request, pair: pair)
            .environment(world.model)
            .defaultAppStorage(defaults)
            .environment(\.controlActiveState, .key)
            .tint(Theme.accent)
            .preferredColorScheme(scheme))
        // The real window (ReviewImageWindow.show): titled, resizable, content size set, minimum 620×470.
        let window = OffscreenWindow(contentRect: NSRect(x: -30000, y: -30000, width: size.width, height: size.height),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Compare Images"
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentViewController = hosting
        window.contentMinSize = NSSize(width: 620, height: 470)
        window.setContentSize(NSSize(width: size.width, height: size.height))
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        windows.append(window)
        await settle(window, seconds: 2)
        if variant.draws { await draw(on: window); await settle(window, seconds: 0.8) }
        if variant.types { await settle(window, seconds: 0.3); typeComment(in: window); await settle(window, seconds: 0.8) }
        save(window, "review-viewer", variant.name, size.name, appearance)
        close(window)
    }

    /// Types into the real comment field of a comparison mode (the field is beside the picture in every mode).
    private func typeComment(in window: NSWindow) {
        let comment = "Looks right, but please check the spacing under the badge before this goes out."
        guard let field: NSTextField = find(in: window.contentView, where: { $0.placeholderString?.localizedCaseInsensitiveContains("optional comment") == true }) else {
            XCTFail("the comment field is not in the comparison mode"); return
        }
        window.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.insertText(comment, replacementRange: NSRange(location: 0, length: 0))
    }

    /// Draws with the real canvas: pointer events into its surface (a circle and an underline), then
    /// types into the real comment field through its field editor.
    private func draw(on window: NSWindow) async {
        guard let surface: ReviewMarkupInput.Surface = find(in: window.contentView) else {
            XCTFail("the mark-up canvas is not in the viewer"); return
        }
        let b = surface.bounds
        func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
            // The surface is flipped: convert its point to window coordinates.
            let location = surface.convert(p, to: nil)
            return NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func stroke(_ points: [CGPoint]) {
            guard let first = points.first, let last = points.last else { return }
            surface.mouseDown(with: event(.leftMouseDown, first))
            for p in points.dropFirst() { surface.mouseDragged(with: event(.leftMouseDragged, p)) }
            surface.mouseUp(with: event(.leftMouseUp, last))
        }
        let center = CGPoint(x: b.minX + b.width * 0.72, y: b.minY + b.height * 0.68)
        let rx = b.width * 0.1, ry = b.height * 0.1
        stroke((0...40).map { i in
            let a = Double(i) / 40 * 2 * .pi
            return CGPoint(x: center.x + CGFloat(cos(a)) * rx, y: center.y + CGFloat(sin(a)) * ry)
        })
        stroke((0...12).map { i in
            CGPoint(x: b.minX + b.width * (0.28 + 0.2 * Double(i) / 12), y: b.minY + b.height * 0.62 + CGFloat(sin(Double(i))) * 3)
        })
        await settle(window, seconds: 0.5)
        let comment = "The ring around the button is too heavy. Please make it thinner and keep the green."
        if let field: NSTextField = find(in: window.contentView, where: { $0.placeholderString?.localizedCaseInsensitiveContains("optional with drawing") == true }) {
            window.makeFirstResponder(field)
            (field.currentEditor() as? NSTextView)?.insertText(comment, replacementRange: NSRange(location: 0, length: 0))
        } else if let text: NSTextView = find(in: window.contentView, where: { $0.isEditable }) {
            window.makeFirstResponder(text)
            text.insertText(comment, replacementRange: NSRange(location: 0, length: 0))
        } else {
            XCTFail("the comment field is not in the viewer")
        }
    }

    // MARK: Windows and pictures

    private func host(_ view: NSView, size: NSSize, style: NSWindow.StyleMask, scheme: ColorScheme) -> NSWindow {
        let window = OffscreenWindow(contentRect: NSRect(x: -30000, y: -30000, width: size.width, height: size.height),
                                     styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentView = view
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        windows.append(window)
        return window
    }

    private func close(_ window: NSWindow) {
        window.contentView = nil
        window.contentViewController = nil
        window.close()
        windows.removeAll { $0 === window }
    }

    /// Lets SwiftUI build, run its tasks, load the pictures and lay the window out.
    ///
    /// Suspends between turns (not a nested run loop), so the work SwiftUI starts (`.task`, image
    /// decoding on another thread that resumes on the main actor) can finish.
    private func settle(_ window: NSWindow, seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
    }

    private func save(_ window: NSWindow, _ scene: String, _ variant: String?, _ size: String, _ appearance: String, crop: CGFloat? = nil) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { XCTFail("no bitmap"); return }
        view.cacheDisplay(in: view.bounds, to: rep)
        redrawGlass(in: view, rep: rep, appearance: window.effectiveAppearance)
        var data = rep.representation(using: .png, properties: [:])
        if let crop, let cg = rep.cgImage {
            let scale = CGFloat(cg.width) / view.bounds.width
            if let cut = cg.cropping(to: CGRect(x: 0, y: 0, width: crop * scale, height: CGFloat(cg.height))) {
                data = NSBitmapImageRep(cgImage: cut).representation(using: .png, properties: [:])
            }
        }
        let url = SnapConfig.file(scene, variant, size, appearance)
        do { try data?.write(to: url); written.append(url); print("SNAP \(url.path)") } catch { XCTFail("\(error)") }
    }

    /// The floating sidebar sits in a glass effect view that `cacheDisplay` draws as a plain white box
    /// without its rows. Its content is drawn on its own and put back over a flat fill in the
    /// window's colours, so the sidebar's real rows and footer show up in the picture.
    private func redrawGlass(in root: NSView, rep: NSBitmapImageRep, appearance: NSAppearance) {
        var glass: [NSView] = []
        var toolbarItems: [NSView] = []
        func walk(_ view: NSView) {
            let name = String(describing: type(of: view))
            if name.contains("GlassEffectView") { glass.append(view); return }
            if name == "NSToolbarItemViewer" { toolbarItems.append(view) }
            view.subviews.forEach(walk)
        }
        walk(root)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        func capture(_ content: NSView, backdrop: Bool) {
            guard content.bounds.width > 0, let part = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
            clearBackgrounds(content)
            content.appearance = appearance
            content.cacheDisplay(in: content.bounds, to: part)
            part.draw(in: root.convert(content.bounds, from: content))
        }
        func hosting(_ v: NSView) -> NSView? {
            if String(describing: type(of: v)).contains("HostingView") { return v }
            for c in v.subviews { if let h = hosting(c) { return h } }
            return nil
        }
        for view in glass {
            let frame = root.convert(view.bounds, from: view)
            let large = view.bounds.width > 100 && view.bounds.height > 200
            appearance.performAsCurrentDrawingAppearance {
                if large {
                    NSColor(Theme.window).setFill()
                    NSBezierPath(roundedRect: frame, xRadius: 18, yRadius: 18).fill()
                } else {
                    // A toolbar platter: a flat capsule where the glass is.
                    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    (dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.07)).setFill()
                    NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2).fill()
                }
            }
            if large, let content = hosting(view), content.bounds.width > 100 { capture(content, backdrop: true) }
        }
        // The toolbar's buttons and controls are drawn again over the capsules.
        for item in toolbarItems where !item.isHidden {
            func hostingItems(_ v: NSView) -> [NSView] {
                if String(describing: type(of: v)).contains("ToolbarItemHostingView") { return [v] }
                return v.subviews.flatMap(hostingItems)
            }
            for inner in hostingItems(item) { capture(inner, backdrop: false) }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// SwiftUI lists are NSTableViews that paint an opaque white background when drawn offscreen.
    private func clearBackgrounds(_ view: NSView) {
        if let table = view as? NSTableView { table.backgroundColor = .clear }
        if let scroll = view as? NSScrollView { scroll.drawsBackground = false; scroll.backgroundColor = .clear }
        if let clip = view as? NSClipView { clip.drawsBackground = false }
        view.subviews.forEach(clearBackgrounds)
    }

    private func dump(_ view: NSView?, depth: Int) {
        guard let view, depth < 16 else { return }
        print("SNAPDUMP \(String(repeating: "  ", count: depth))\(type(of: view)) \(view.frame) hidden=\(view.isHidden)")
        for child in view.subviews { dump(child, depth: depth + 1) }
    }

    private func find<V: NSView>(in view: NSView?, where match: (V) -> Bool = { _ in true }) -> V? {
        guard let view else { return nil }
        if let found = view as? V, match(found) { return found }
        for child in view.subviews { if let found: V = find(in: child, where: match) { return found } }
        return nil
    }
}

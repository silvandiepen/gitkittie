import SwiftUI
import UIKit
import XCTest
import GitKanbanKit
import GitKittieKit

/// Snapshot harness for the iPhone app (GKT-022): `tools/snap tasks <scene> --ios` runs this in the
/// `iPhone 17 Pro Max` simulator. The app's real views (`RootView`, `ReviewInboxView`,
/// `ReviewDetailView`, `ReviewImageComparison`) are hosted in a window the size of the phone's
/// screen, over a real folder board read by the real `AppModel` (`SnapWorld`, in `swift/TasksSnapshots`),
/// and drawn from the window's layer tree, which captures UIKit's real controls. Runs only when `SNAP_RUN=1`.
/// The app's sources are built into this bundle: the app itself is never launched.
@MainActor
final class IOSSnapshotTests: XCTestCase {
    private var world: SnapWorld!
    private var written: [URL] = []

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SNAP_RUN"] == "1", "Run through tools/snap")
        world = try await SnapWorld.make()
    }

    override func tearDown() async throws {
        world?.removeSceneDefaults()
        world?.cleanup()
    }

    func testSnapshots() async throws {
        let size = CGSize(width: 440, height: 956)   // iPhone 17 Pro Max, in points
        guard SnapConfig.wants(size: "iphone") else { return }
        for appearance in SnapConfig.appearances {
            let scheme: ColorScheme = appearance == "light" ? .light : .dark
            if SnapConfig.wants("board") { await shoot("board", nil, size, appearance, scheme) { self.screen(RootView()) } }
            if SnapConfig.wants("sidebar") {
                world.model.closeRepo()
                await shoot("sidebar", nil, size, appearance, scheme) { self.screen(RootView()) }
                await world.reopenPets()
            }
            if SnapConfig.wants("review-list") {
                await shoot("review-list", nil, size, appearance, scheme) { self.screen(NavigationStack { ReviewInboxView() }) }
                if let site = world.request("PETS-1-site") {
                    await shoot("review-list", "request", size, appearance, scheme) { self.screen(NavigationStack { ReviewDetailView(ref: site.ref) }) }
                    await shoot("review-list", "comments", size, appearance, scheme) {
                        self.screen(NavigationStack { ReviewAllComments(ref: site.ref) { _ in }.navigationTitle("Comments") })
                    }
                }
                if let long = world.request("PETS-3-flow") {
                    await shoot("review-list", "long-names", size, appearance, scheme) { self.screen(NavigationStack { ReviewDetailView(ref: long.ref) }) }
                }
                if let plan = world.request("PETS-5-plan") {
                    await shoot("review-list", "document", size, appearance, scheme) { self.screen(NavigationStack { ReviewDetailView(ref: plan.ref) }) }
                }
            }
            for variant in ["next", "caught-up"] where SnapConfig.wants("review-finished", variant: variant) {
                await finished(variant, size, appearance, scheme)
            }
            for variant in Self.viewerVariants where SnapConfig.wants("review-viewer", variant: variant.name) {
                await viewer(variant, size, appearance, scheme)
            }
        }
        print("SNAP-WRITTEN \(written.count)")
        XCTAssertFalse(written.isEmpty, "no scene matched SNAP_SCENES")
    }

    // MARK: Finished request

    /// The real flow: a request is open, everything still waiting in it is decided (the single write a one-item
    /// request makes), and the finished state shows. `next`: other requests still wait. `caught-up`: they were
    /// all decided first. A fresh board each time, as the decisions are written to it.
    private func finished(_ variant: String, _ size: CGSize, _ appearance: String, _ scheme: ColorScheme) async {
        let saved = world
        guard let fresh = try? await SnapWorld.make() else { XCTFail("no fresh board"); return }
        world = fresh
        defer { fresh.removeSceneDefaults(); fresh.cleanup(); world = saved }
        guard let flow = fresh.request("PETS-3-flow") else { XCTFail("the fixture request is missing"); return }
        await shoot("review-finished", variant, size, appearance, scheme, afterSettle: { _ in
            if variant == "caught-up" {
                for other in fresh.model.openReviewRequests where other.ref != flow.ref {
                    _ = await fresh.model.decideAll(other, status: .approved)
                }
            }
            if let current = fresh.model.reviewRequest(flow.ref) { _ = await fresh.model.decideAll(current, status: .approved) }
            await fresh.model.loadReviewInbox()
        }) { self.screen(NavigationStack { ReviewDetailView(ref: flow.ref) }) }
    }

    // MARK: Viewer

    struct ViewerVariant {
        let name: String
        var item = "badge"
        var mode = ""
        var draws = false
        var types = false
    }

    static let viewerVariants = [
        ViewerVariant(name: "panel-open"),
        ViewerVariant(name: "markup", draws: true),
        ViewerVariant(name: "held", item: SnapWorld.longItem),
        ViewerVariant(name: "toggle", mode: "Toggle"),
        ViewerVariant(name: "side-by-side", mode: "Side by Side"),
        ViewerVariant(name: "overlay", mode: "Overlay"),
        ViewerVariant(name: "wipe", mode: "Wipe"),
        ViewerVariant(name: "side-by-side-typed", mode: "Side by Side", types: true),
    ]

    private func viewer(_ variant: ViewerVariant, _ size: CGSize, _ appearance: String, _ scheme: ColorScheme) async {
        guard let request = world.request("PETS-1-site"), let item = request.items.first(where: { $0.id == variant.item }) else {
            XCTFail("the fixture request or its item is missing"); return
        }
        let pair = ReviewImagePair(before: item.before, after: item.file,
                                   afterLabel: item.before == nil ? item.id : "After", itemID: item.id)
        let defaults = world.defaults(["reviewComparisonMode": variant.mode, AppearancePreference.key: appearance])
        await shoot("review-viewer", variant.name, size, appearance, scheme, settle: 2.5, afterSettle: { window in
            if variant.types {
                if let field: UITextField = self.find(in: window, where: { $0.placeholder?.contains("Optional comment") == true }) {
                    field.becomeFirstResponder()
                    field.insertText("Looks right, but please check the spacing under the badge before this goes out.")
                } else if let text: UITextView = self.find(in: window, where: { $0.isEditable }) {
                    text.becomeFirstResponder()
                    text.insertText("Looks right, but please check the spacing under the badge before this goes out.")
                } else { XCTFail("the comment field is not in the comparison mode") }
            }
            guard variant.draws else { return }
            await self.draw(on: window)
        }) {
            AnyView(ReviewImageComparison(request: request, pair: pair)
                .environment(self.world.model)
                .defaultAppStorage(defaults)
                .tint(Theme.accent)
                .preferredColorScheme(scheme))
        }
    }

    /// Draws with the real canvas (its drag handler) and types in the real comment field.
    private func draw(on window: UIWindow) async {
        guard let surface: ReviewMarkupInput.Surface = find(in: window) else { XCTFail("the mark-up canvas is not in the viewer"); return }
        let b = surface.bounds
        let center = CGPoint(x: b.width * 0.7, y: b.height * 0.6)
        let points = (0...40).map { i -> CGPoint in
            let a = Double(i) / 40 * 2 * .pi
            return CGPoint(x: center.x + CGFloat(cos(a)) * b.width * 0.12, y: center.y + CGFloat(sin(a)) * b.height * 0.08)
        }
        if let first = points.first, let last = points.last {
            surface.input?.drag(first, first, .start)
            for p in points.dropFirst() { surface.input?.drag(first, p, .move) }
            surface.input?.drag(first, last, .end)
        }
        try? await Task.sleep(for: .milliseconds(600))
        if let field: UITextField = find(in: window, where: { $0.placeholder?.contains("Optional with drawing") == true }) {
            field.becomeFirstResponder()
            field.insertText("The ring around the button is too heavy. Please make it thinner.")
        } else if let text: UITextView = find(in: window, where: { $0.isEditable }) {
            text.becomeFirstResponder()
            text.insertText("The ring around the button is too heavy. Please make it thinner.")
        }
    }

    // MARK: Hosting

    private func screen<V: View>(_ view: V) -> AnyView {
        AnyView(view
            .boardTransfer()
            .environment(world.model)
            .defaultAppStorage(world.defaults())
            .boardAccent(world.model, scheme: .dark)
            .tint(Theme.accent))
    }

    private func shoot(_ scene: String, _ variant: String?, _ size: CGSize, _ appearance: String, _ scheme: ColorScheme,
                       settle seconds: Double = 2, afterSettle: ((UIWindow) async -> Void)? = nil,
                       _ content: () -> AnyView) async {
        let host = UIHostingController(rootView: AnyView(content().preferredColorScheme(scheme)))
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = scheme == .light ? .light : .dark
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        await wait(window, seconds)
        if let afterSettle { await afterSettle(window); await wait(window, 0.8) }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        window.layoutIfNeeded()
        // No app runs in this bundle, so `drawHierarchy` has no screen to draw from: the layer tree is rendered.
        let image = renderer.image { context in window.layer.render(in: context.cgContext) }
        let url = SnapConfig.file(scene, variant, "iphone", appearance)
        do { try image.pngData()?.write(to: url); written.append(url); print("SNAP \(url.path)") } catch { XCTFail("\(error)") }
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Suspends between turns so SwiftUI's `.task`s and the pictures' decoding can finish.
    private func wait(_ window: UIWindow, _ seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
        }
    }

    private func find<V: UIView>(in view: UIView, where match: (V) -> Bool = { _ in true }) -> V? {
        if let found = view as? V, match(found) { return found }
        for child in view.subviews { if let found: V = find(in: child, where: match) { return found } }
        return nil
    }
}

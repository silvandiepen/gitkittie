import SwiftUI

#if os(macOS)
import AppKit
import GitKanbanKit

/// Keeps an image window alive while its review is visible in the main window or behind it.
@MainActor
final class ReviewImageWindow: NSWindowController, NSWindowDelegate {
    private static var open: [ObjectIdentifier: ReviewImageWindow] = [:]
    private var didClose: (() -> Void)?
    var allowsClose = true

    static func show<Content: View>(_ title: String, model: AppModel, colorScheme: ColorScheme,
                                    onClose: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        let controller = ReviewImageWindow(window: window)
        let id = ObjectIdentifier(controller)
        open[id] = controller
        controller.didClose = onClose
        window.delegate = controller
        window.title = title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentViewController = NSHostingController(rootView: content()
            .environment(model)
            .environment(\.reviewImageWindow, controller)
            .tint(Theme.accent)
            .preferredColorScheme(colorScheme))
        window.contentMinSize = NSSize(width: 620, height: 470)
        window.setContentSize(NSSize(width: 900, height: 680))
        window.center()
        controller.showWindow(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { allowsClose }

    func windowWillClose(_ notification: Notification) {
        didClose?()
        didClose = nil
        window?.contentViewController = nil
        Self.open.removeValue(forKey: ObjectIdentifier(self))
    }
}

private struct ReviewImageWindowKey: EnvironmentKey {
    static let defaultValue: ReviewImageWindow? = nil
}

extension EnvironmentValues {
    var reviewImageWindow: ReviewImageWindow? {
        get { self[ReviewImageWindowKey.self] }
        set { self[ReviewImageWindowKey.self] = newValue }
    }
}

private struct ReviewImageWindowPresenter<Item: Identifiable, ImageContent: View>: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Binding var item: Item?
    let title: String
    let imageContent: (Item) -> ImageContent

    func body(content: Content) -> some View {
        content.onChange(of: item?.id) { _, _ in
            guard let item else { return }
            ReviewImageWindow.show(title, model: model, colorScheme: colorScheme, onClose: {
                if self.item?.id == item.id { self.item = nil }
            }) { imageContent(item) }
        }
    }
}

private struct ReviewImageWindowRequest: Identifiable {
    var id: Bool { true }
}

extension View {
    func reviewImageWindow<Item: Identifiable, Content: View>(_ item: Binding<Item?>, title: String,
                                                               @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        modifier(ReviewImageWindowPresenter(item: item, title: title, imageContent: content))
    }

    func reviewImageWindow<Content: View>(isPresented: Binding<Bool>, title: String,
                                         @ViewBuilder content: @escaping () -> Content) -> some View {
        let request = Binding<ReviewImageWindowRequest?>(
            get: { isPresented.wrappedValue ? ReviewImageWindowRequest() : nil },
            set: { isPresented.wrappedValue = $0 != nil })
        return reviewImageWindow(request, title: title) { _ in content() }
    }
}
#endif

/// Closes either the Mac's resizable window or the mobile presentation.
struct ReviewImageDismiss {
    let presentation: DismissAction
    #if os(macOS)
    var window: ReviewImageWindow?
    #endif

    @MainActor func callAsFunction() {
        #if os(macOS)
        if let window { window.close(); return }
        #endif
        presentation()
    }
}

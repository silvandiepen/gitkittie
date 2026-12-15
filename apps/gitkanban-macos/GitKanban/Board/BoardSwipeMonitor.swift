import AppKit
import GitKanbanKit
import SwiftUI

/// Listens for the trackpad's swipe gesture (not a scroll, so the lanes' own horizontal
/// scrolling is left alone) and reports which way it went: a swipe to the left goes on to
/// the next board, a swipe to the right back.
struct BoardSwipeMonitor: NSViewRepresentable {
    let onSwipe: (LaneSwipe) -> Void

    final class Coordinator {
        var monitor: Any?
        var onSwipe: (LaneSwipe) -> Void = { _ in }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .swipe) { event in
            guard event.window?.isKeyWindow == true, abs(event.deltaX) > abs(event.deltaY) else { return event }
            coordinator.onSwipe(event.deltaX > 0 ? .forward : .back)
            return nil
        }
        return NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.onSwipe = onSwipe }
}

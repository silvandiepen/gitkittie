import GitKanbanKit
import GitKittieKit
import SwiftUI

extension View {
    /// Press and hold a picture that has an original (`item.before`): the original shows in place,
    /// with a "Before" label, until the finger or the mouse button is released. A plain tap runs
    /// `onTap`; a tap that ends a hold does not. Without a before picture the view is left alone.
    @ViewBuilder
    func reviewHoldCompare(request: ReviewRequest, item: ReviewItem, maxPixel: Int = 1600, onDark: Bool = false,
                           onTap: (() -> Void)? = nil) -> some View {
        if item.kind == .image, let before = item.before {
            modifier(ReviewHoldCompare(request: request, before: before, maxPixel: maxPixel, onDark: onDark,
                                       onTap: onTap))
        } else if let onTap {
            onTapGesture(perform: onTap)
        } else {
            self
        }
    }
}

private struct ReviewHoldCompare: ViewModifier {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    let before: String
    let maxPixel: Int
    let onDark: Bool
    let onTap: (() -> Void)?

    @GestureState private var holding = false
    @State private var peeking = false
    @State private var lastHold = Date.distantPast

    private var showsBefore: Bool { holding || peeking }

    func body(content: Content) -> some View {
        content
            .overlay {
                if showsBefore {
                    ReviewImage(request: request, file: before, maxPixel: maxPixel)
                        .background(onDark ? Color.black : Color.clear)
                        .background(.background)
                        .overlay(alignment: .top) {
                            Text("Before")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                                .padding(.top, 10)
                                .accessibilityIdentifier("reviewHoldCompareLabel")
                        }
                        .allowsHitTesting(false)
                        .transition(.identity)
                }
            }
            .simultaneousGesture(
                TapGesture().onEnded { if Date().timeIntervalSince(lastHold) > 0.4 { onTap?() } },
                including: onTap == nil ? .none : .all
            )
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.35, maximumDistance: 12)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .updating($holding) { value, state, _ in
                        if case .second(true, _) = value { state = true }
                    }
            )
            .onChange(of: holding) { _, now in if !now { lastHold = Date() } }
            .sensoryFeedback(.impact(weight: .light), trigger: holding)
            // The same, for VoiceOver and Switch Control: the original shows for a moment.
            .accessibilityAction(named: "Show before") {
                peeking = true
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    peeking = false
                }
            }
            // Ready before the first hold, so the switch is instant.
            .task(id: "\(request.ref.id)/\(before)@\(maxPixel)") {
                _ = await ReviewImageCache.load(model, request, file: before, maxPixel: maxPixel)
            }
    }
}

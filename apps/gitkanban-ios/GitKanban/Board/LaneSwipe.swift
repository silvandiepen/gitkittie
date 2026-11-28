import GitKanbanKit
import GitKittieKit
import SwiftUI

/// Swipe a task in the lanes view to the next lane (left) or the previous one (right): the same
/// move as dragging it onto that lane or choosing it in Move to (GITKITTIE-144). While the finger
/// is down the card follows it and the lane it would land in shows behind it; let go past the
/// threshold to move it, or short of it to leave it. VoiceOver gets the same two moves as actions.
private struct SwipeToMoveLane: ViewModifier {
    @Environment(AppModel.self) private var model
    let card: Card
    @State private var offset: CGFloat = 0
    /// How far the card has to be pulled before letting go moves it.
    private let threshold: CGFloat = 96

    private var forward: Lane? { model.swipeTarget(of: card, .forward) }
    private var back: Lane? { model.swipeTarget(of: card, .back) }
    /// The lane the current offset would move to: left is forward, right is back.
    private var target: Lane? { offset < 0 ? forward : (offset > 0 ? back : nil) }

    func body(content: Content) -> some View {
        content
            .offset(x: offset)
            .background { hint }
            .simultaneousGesture(
                DragGesture(minimumDistance: 24, coordinateSpace: .local)
                    .onChanged { value in
                        // Mostly sideways only: a scroll up or down must not start a move.
                        guard abs(value.translation.width) > abs(value.translation.height) * 1.6 else { return }
                        let width = value.translation.width
                        // Rubber-band towards a side with no lane to go to.
                        let hasLane = width < 0 ? forward != nil : back != nil
                        offset = hasLane ? width : width / 6
                    }
                    .onEnded { value in
                        let width = value.translation.width
                        let direction: LaneSwipe = width < 0 ? .forward : .back
                        let isSideways = abs(width) > abs(value.translation.height) * 1.6
                        withAnimation(.snappy(duration: 0.22)) { offset = 0 }
                        guard isSideways, abs(width) >= threshold else { return }
                        Task { await model.swipe(card, direction) }
                    }
            )
            .accessibilityActions {
                if let forward { Button("Move to \(forward.name)") { move(.forward) } }
                if let back { Button("Move to \(back.name)") { move(.back) } }
            }
    }

    private func move(_ direction: LaneSwipe) { Task { await model.swipe(card, direction) } }

    /// Behind the card: the destination lane, on the side the card is pulled from.
    @ViewBuilder private var hint: some View {
        if offset != 0, let target {
            let color = laneColor(target, model.board?.config ?? EffectiveConfig())
            let armed = abs(offset) >= threshold
            HStack {
                if offset > 0 { label(target, color, armed) ; Spacer() } else { Spacer(); label(target, color, armed) }
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(color.opacity(armed ? 0.28 : 0.14), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(true)
        }
    }

    private func label(_ lane: Lane, _ color: Color, _ armed: Bool) -> some View {
        Label(lane.name, systemImage: offset < 0 ? "arrow.right.circle.fill" : "arrow.left.circle.fill")
            .labelStyle(.titleAndIcon)
            .font(.callout.weight(.semibold))
            .foregroundStyle(color)
            .scaleEffect(armed ? 1.05 : 1)
    }
}

extension View {
    /// Swipe sideways to move the task into the next or previous lane.
    func swipeToMoveLane(card: Card) -> some View { modifier(SwipeToMoveLane(card: card)) }
}

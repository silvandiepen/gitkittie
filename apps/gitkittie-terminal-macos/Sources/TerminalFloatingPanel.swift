import SwiftUI

/// What an answered card shows for a moment before it leaves: a check or a cross and one word.
struct TerminalDockOutcome: Equatable {
    let symbol: String
    let text: String
    let positive: Bool

    static let approved = TerminalDockOutcome(symbol: "checkmark.circle.fill", text: "Approved", positive: true)
    static let declined = TerminalDockOutcome(symbol: "xmark.circle.fill", text: "Declined", positive: false)
    static let answered = TerminalDockOutcome(symbol: "checkmark.circle.fill", text: "Answered", positive: true)
    static let skipped = TerminalDockOutcome(symbol: "forward.circle.fill", text: "Skipped", positive: false)
}

/// The result line an answered card shows in place of its buttons.
struct TerminalDockOutcomeRow: View {
    let outcome: TerminalDockOutcome

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: outcome.symbol).foregroundStyle(outcome.positive ? Color.green : Color.red)
            Text(outcome.text).font(.subheadline.weight(.semibold))
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(outcome.text)
        .accessibilityIdentifier("terminal-dock-outcome")
    }
}

extension View {
    /// The look of the cards that float above a session's controls: dark glass, rounded, inset, softly shadowed.
    func terminalFloatingPanel() -> some View {
        modifier(TerminalFloatingPanelStyle())
    }
}

private struct TerminalFloatingPanelStyle: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content
            .environment(\.colorScheme, .dark)
            .padding(14)
            .background {
                ZStack {
                    Color.black.opacity(0.6)
                    Rectangle().fill(.ultraThinMaterial)
                }
                .clipShape(shape)
            }
            .overlay { shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
    }
}

/// Holds a card at the bottom of a session. It slides in when something needs an answer; once answered it shows the
/// result for a moment, then slides down and fades out (a plain fade when Reduce Motion is on).
struct TerminalFloatingDock<Item: Identifiable & Equatable, Content: View>: View {
    let item: Item?
    /// Set when the user's answer was taken; shown in the card while it leaves.
    let outcome: TerminalDockOutcome?
    @ViewBuilder let content: (Item, TerminalDockOutcome?) -> Content

    @State private var shown: Item?
    @State private var leaving: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var transition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity)
    }

    var body: some View {
        ZStack {
            if let shown {
                content(shown, item == nil ? outcome : nil)
                    .id(shown.id)
                    .transition(transition)
            }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: item, initial: true) { _, current in
            leaving?.cancel()
            if let current {
                withAnimation(.smooth(duration: 0.3)) { shown = current }
            } else if shown != nil {
                leaving = Task { @MainActor in
                    // An answer that was taken is shown for a moment; a request answered elsewhere leaves at once.
                    if outcome != nil { try? await Task.sleep(for: .milliseconds(900)) }
                    guard !Task.isCancelled else { return }
                    withAnimation(.smooth(duration: 0.35)) { shown = nil }
                }
            }
        }
        .onDisappear { leaving?.cancel() }
    }
}

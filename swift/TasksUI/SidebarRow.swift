import SwiftUI

// The Mac sidebar's rows, drawn the way GitKittie Terminal draws its own
// (apps/gitkittie-terminal-macos/Sources/TerminalSidebarRow.swift): a row is a button with a
// fill of its own for hover, pressed and selected, instead of the system's grey list selection.
// Candidate for GitKittieUI, so Terminal and Tasks share one row.

/// The fill of a sidebar row: the row's colour when selected, a faint wash on hover and while pressed.
enum SidebarRowFill {
    static func color(selected: Bool, dimmed: Bool = false, hovered: Bool, pressed: Bool, tint: Color) -> Color {
        // A board whose own part is the selected row: lighter, so the part reads as the selection.
        if selected && dimmed { return tint.opacity(pressed ? 0.20 : 0.10) }
        if selected { return tint.opacity(pressed ? 0.34 : 0.24) }
        if pressed { return Color.primary.opacity(0.16) }
        return hovered ? Color.primary.opacity(0.08) : .clear
    }
}

#if os(macOS)
/// Hover, pressed and selected looks for a sidebar row (Terminal's metrics: 8 / 5 padding, radius 8).
struct SidebarRowStyle: ButtonStyle {
    let selected: Bool
    var dimmed = false
    let hovered: Bool
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(SidebarRowFill.color(selected: selected, dimmed: dimmed, hovered: hovered,
                                                        pressed: configuration.isPressed, tint: tint)))
            .overlay { if selected && !dimmed { shape.strokeBorder(tint.opacity(0.5), lineWidth: 1) } }
            .contentShape(shape)
            .animation(.easeOut(duration: 0.12), value: hovered)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// The pointing-hand cursor while the pointer is over the view.
struct SidebarPointerCursor: ViewModifier {
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside, !pushed { NSCursor.pointingHand.push(); pushed = true }
                else if !inside, pushed { NSCursor.pop(); pushed = false }
            }
            .onDisappear { if pushed { NSCursor.pop(); pushed = false } }
    }
}

/// A sidebar row: one click anywhere on it acts. `indent` is the row's leading offset (0 for a
/// board under its repository, 16 for a part under its board, as in Terminal's folders).
struct SidebarRow<Label: View>: View {
    let selected: Bool
    var dimmed = false
    var tint: Color = Theme.accent
    var indent: CGFloat = 0
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovered = false

    var body: some View {
        Button(action: action, label: label)
            .buttonStyle(SidebarRowStyle(selected: selected, dimmed: dimmed, hovered: hovered, tint: tint))
            .onHover { hovered = $0 }
            .modifier(SidebarPointerCursor())
            .padding(.leading, indent)
            .selectionDisabled()
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The bar floating over the foot of the sidebar: rounded, on a material, inset from the edges
/// (Terminal's `TerminalFloatingBar`).
struct SidebarFloatingBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Theme.bar.opacity(0.82))
                }
            }
            .overlay(shape.stroke(Theme.stroke, lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 10, y: 3)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .padding(.top, 4)
    }
}
#endif

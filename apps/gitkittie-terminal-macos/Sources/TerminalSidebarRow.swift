import SwiftUI

extension TerminalAgentName {
    /// The colour of the agent's mark; also the tint of its selected sidebar row.
    var tint: Color {
        switch self {
        case .claude: Color(red: 1, green: 0.63, blue: 0.46)
        case .codex: Color(red: 0.56, green: 0.83, blue: 1)
        case .gemini: Color(red: 0.64, green: 0.67, blue: 1)
        case .opencode: Color(red: 0.68, green: 0.88, blue: 0.77)
        case .grok: Color(red: 0.86, green: 0.86, blue: 0.9)
        }
    }
}

/// The fill of a sidebar session row: the session's colour when selected, a faint wash on hover and while pressed.
enum TerminalSidebarRowFill {
    static func color(selected: Bool, hovered: Bool, pressed: Bool, tint: Color) -> Color {
        if selected { return tint.opacity(pressed ? 0.34 : 0.24) }
        if pressed { return Color.primary.opacity(0.16) }
        return hovered ? Color.primary.opacity(0.08) : .clear
    }
}

#if os(macOS)
/// The Mac sidebar's hierarchy: a host is a section header, a folder a group header a small step in, and its agents one more
/// step, so the agent's icon sits in the column of the folder's icon. Everything is drawn from these numbers.
enum TerminalSidebarMetrics {
    /// Folders, and agents directly under a host, start this far in (outside the row's own 8pt padding).
    static let base: CGFloat = 8
    /// One step of nesting: an agent in a folder, a subagent under an agent.
    static let step: CGFloat = 14
    /// Every icon in the sidebar sits in a box this size.
    static let icon: CGFloat = 18
    /// The disclosure chevron's width.
    static let chevron: CGFloat = 8
    /// The gap between a row's chevron, icon and name.
    static let gap: CGFloat = 6
    /// The row's own padding (inside its selection fill).
    static let rowPadding: CGFloat = 8
    static let hostGap: CGFloat = 12
    static let agentGap: CGFloat = 2
    static let groupGap: CGFloat = 6

    static func indent(nested: Bool) -> CGFloat { nested ? base + step : base }
    /// Where the guide line runs: under the folder's chevron.
    static var guideX: CGFloat { base + rowPadding + chevron / 2 }
}

/// A faint vertical guide along the rows of a folder, from under its chevron to its last row.
struct TerminalSidebarGuide: ViewModifier {
    var active = true

    func body(content: Content) -> some View {
        content.overlay(alignment: .topLeading) {
            if active { Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)
                .padding(.leading, TerminalSidebarMetrics.guideX - 0.5)
                .allowsHitTesting(false).accessibilityHidden(true) }
        }
    }
}

/// A host's title as a section header: a small chevron, its icon and its name, quiet so it does not look like a row.
struct TerminalSidebarHostTitle: View {
    let name: String
    let icon: String
    let color: Color
    let collapsed: Bool

    var body: some View {
        HStack(spacing: TerminalSidebarMetrics.gap) {
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(collapsed ? -90 : 0))
                .frame(width: TerminalSidebarMetrics.chevron)
            Image(systemName: icon).foregroundStyle(color)
                .frame(width: TerminalSidebarMetrics.icon, height: TerminalSidebarMetrics.icon)
            Text(name).lineLimit(1).truncationMode(.middle)
                .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
        }
        .textCase(nil)
        .contentShape(Rectangle())
    }
}

/// A session row as a button: one click anywhere on the row opens it, with hover, pressed and selected looks of its own
/// instead of the system's grey list selection.
struct TerminalSidebarRowStyle: ButtonStyle {
    let selected: Bool
    let hovered: Bool
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(TerminalSidebarRowFill.color(selected: selected, hovered: hovered,
                                                                 pressed: configuration.isPressed, tint: tint)))
            .overlay { if selected { shape.strokeBorder(tint.opacity(0.5), lineWidth: 1) } }
            .contentShape(shape)
            .animation(.easeOut(duration: 0.12), value: hovered)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// The pointing-hand cursor while the pointer is over the view.
struct TerminalPointerCursor: ViewModifier {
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
#endif

/// A small spinner for a row whose session is connecting.
struct TerminalRowSpinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.small)
            .scaleEffect(0.7)
            .frame(width: 16, height: 16)
            .accessibilityLabel("Connecting")
    }
}

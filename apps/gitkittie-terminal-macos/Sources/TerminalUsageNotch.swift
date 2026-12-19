import SwiftUI

/// Where the sidebar's floating usage bar lives: docked at the foot of the sidebar, or folded into a notch on an edge.
enum TerminalUsageBarPlacement: String {
    case docked, left, right
}

/// Owns the placement of the usage bar (persisted in UserDefaults, the store behind AppStorage, per platform), the open state
/// of the notch's panel and the drag in flight. The bar's grip and the notch both report drags here; the layer draws them.
@MainActor @Observable final class TerminalUsageBarController {
    #if os(macOS)
    private static let platform = "mac"
    /// Room kept free at the bottom of the window.
    static let bottomReserve: CGFloat = 24
    #else
    private static let platform = "ios"
    /// Room kept free at the bottom of the screen, so the notch never sits on the terminal's key bar.
    static let bottomReserve: CGFloat = 120
    #endif
    static let notchSize = CGSize(width: 28, height: 64)
    /// How close to a window edge a drop must be to fold the docked bar into a notch.
    static let edgeZone: CGFloat = 72
    static let dockHeight: CGFloat = 96

    private let defaults: UserDefaults
    private(set) var placement: TerminalUsageBarPlacement
    /// Vertical position of the notch, 0 at the top of the usable range and 1 at the bottom.
    private(set) var fraction: Double
    var expanded = false
    /// The drag in flight, in the layer's own coordinates, and the placement it started from.
    private(set) var dragPoint: CGPoint?
    private(set) var dragSource: TerminalUsageBarPlacement?
    /// The layer's frame in global coordinates, set by the layer.
    var bounds: CGRect = .zero
    var reduceMotion = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        placement = defaults.string(forKey: "terminal.usageBar.placement.\(Self.platform)")
            .flatMap(TerminalUsageBarPlacement.init(rawValue:)) ?? .docked
        let stored = defaults.object(forKey: "terminal.usageBar.fraction.\(Self.platform)") as? Double
        fraction = min(1, max(0, stored ?? 0.5))
    }

    var animation: Animation? { reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.72) }
    var isDragging: Bool { dragPoint != nil }

    /// Where a drop at `point` would put the bar.
    static func target(at point: CGPoint, in size: CGSize, from source: TerminalUsageBarPlacement)
        -> (placement: TerminalUsageBarPlacement, fraction: Double) {
        let fraction = fraction(forY: point.y, in: size)
        if source != .docked, point.x < min(size.width, 280), point.y > size.height - dockHeight - 8 {
            return (.docked, fraction)
        }
        if source == .docked {
            if point.x < edgeZone { return (.left, fraction) }
            if point.x > size.width - edgeZone { return (.right, fraction) }
            return (.docked, fraction)
        }
        return (point.x < size.width / 2 ? .left : .right, fraction)
    }

    static func range(in size: CGSize) -> ClosedRange<CGFloat> {
        let low = notchSize.height / 2 + 8
        return low...max(low, size.height - bottomReserve - notchSize.height / 2)
    }

    static func fraction(forY y: CGFloat, in size: CGSize) -> Double {
        let range = range(in: size)
        guard range.upperBound > range.lowerBound else { return 0.5 }
        return Double(min(1, max(0, (y - range.lowerBound) / (range.upperBound - range.lowerBound))))
    }

    static func y(forFraction fraction: Double, in size: CGSize) -> CGFloat {
        let range = range(in: size)
        return range.lowerBound + CGFloat(fraction) * (range.upperBound - range.lowerBound)
    }

    var target: (placement: TerminalUsageBarPlacement, fraction: Double)? {
        guard let dragPoint, let dragSource else { return nil }
        return Self.target(at: dragPoint, in: bounds.size, from: dragSource)
    }

    func drag(to global: CGPoint, from source: TerminalUsageBarPlacement) {
        expanded = false
        dragSource = source
        dragPoint = CGPoint(x: global.x - bounds.minX, y: global.y - bounds.minY)
    }

    func drop() {
        let result = target
        dragPoint = nil
        dragSource = nil
        if let result { move(to: result.placement, fraction: result.fraction) }
    }

    func move(to placement: TerminalUsageBarPlacement, fraction: Double? = nil) {
        withAnimation(animation) {
            expanded = false
            self.placement = placement
            if let fraction { self.fraction = min(1, max(0, fraction)) }
        }
        defaults.set(placement.rawValue, forKey: "terminal.usageBar.placement.\(Self.platform)")
        defaults.set(self.fraction, forKey: "terminal.usageBar.fraction.\(Self.platform)")
    }
}

/// The handle on the docked bar: drag it to an edge to fold the bar into a notch.
struct TerminalUsageBarGrip: View {
    let controller: TerminalUsageBarController

    var body: some View {
        Capsule().fill(.secondary.opacity(0.45)).frame(width: 34, height: 4)
            .frame(maxWidth: .infinity).frame(height: 14)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .onChanged { controller.drag(to: $0.location, from: .docked) }
                    .onEnded { _ in controller.drop() }
            )
            .help("Drag to the left or right edge to fold this bar into a notch")
            .contextMenu {
                Button("Move to Left Edge", systemImage: "rectangle.lefthalf.inset.filled") { controller.move(to: .left) }
                Button("Move to Right Edge", systemImage: "rectangle.righthalf.inset.filled") { controller.move(to: .right) }
            }
            .accessibilityElement()
            .accessibilityLabel("Usage bar position")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Move to Left Edge") { controller.move(to: .left) }
            .accessibilityAction(named: "Move to Right Edge") { controller.move(to: .right) }
    }
}

/// The notch's face: a half-capsule against its edge with one gauge for the tightest limit (what is left of it), an
/// alert icon when a limit is nearly used up or an account needs setup, and a different icon when a session waits
/// for an approval.
private struct TerminalUsageNotchBadge: View {
    let side: TerminalUsageBarPlacement
    /// The window with the least left across the shown accounts.
    let tightest: TerminalUsageWindow?
    let label: String
    let limitAlert: Bool
    let approval: Bool

    var body: some View {
        let radius = TerminalUsageBarController.notchSize.width / 2
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: side == .left ? 0 : radius, bottomLeadingRadius: side == .left ? 0 : radius,
            bottomTrailingRadius: side == .left ? radius : 0, topTrailingRadius: side == .left ? radius : 0,
            style: .continuous)
        VStack(spacing: 4) {
            if let tightest {
                TerminalUsageRing(value: tightest.used_percent, lineWidth: 3, showsValue: false, showsRemaining: true,
                                  label: label)
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: "gauge.with.dots.needle.33percent").font(.caption).foregroundStyle(.secondary)
            }
            if approval {
                Image(systemName: "hand.raised.fill").font(.caption2).foregroundStyle(UsageStyle.accent)
            }
            if limitAlert {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
            }
        }
        .padding(.leading, side == .left ? 0 : 4).padding(.trailing, side == .left ? 4 : 0)
        .frame(width: TerminalUsageBarController.notchSize.width, height: TerminalUsageBarController.notchSize.height)
        .background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(UsageStyle.bar.opacity(0.85))
            }
        }
        .overlay(shape.stroke(UsageStyle.stroke, lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 8, x: side == .left ? 2 : -2, y: 2)
    }
}

/// Draws the notch, its expanded panel and the drop hints over the whole workspace. Everything else passes events through.
struct TerminalUsageBarLayer<Panel: View>: View {
    let controller: TerminalUsageBarController
    let model: TerminalUsageModel
    let hosts: [TerminalHost]
    /// A session somewhere is waiting for an approval.
    let needsApproval: Bool
    @ViewBuilder let panel: Panel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(TerminalUsageHidden.storageKey) private var hidden = TerminalUsageHidden()

    private var accounts: [TerminalUsageAccount] {
        hosts.flatMap { hidden.visible(model.reports[$0.id] ?? [], on: $0.id) }
            .sorted { ($0.worstWindow?.used_percent ?? -1) > ($1.worstWindow?.used_percent ?? -1) }
    }

    /// A limit is nearly used up, or an account needs setup or a sign-in.
    private var limitAlert: Bool {
        accounts.contains {
            ($0.worstWindow?.used_percent ?? 0) >= 90 || ["not_set_up", "signed_out", "unavailable"].contains($0.state)
        }
    }

    private var tightest: (account: TerminalUsageAccount, window: TerminalUsageWindow)? {
        accounts.first.flatMap { account in account.worstWindow.map { (account, $0) } }
    }

    /// "Claude Work, 5-hour limit, 12 percent left. A session is waiting for an approval. A limit is nearly used up."
    private var value: String {
        var parts: [String] = []
        if let tightest {
            parts.append("\(tightest.account.title), \(tightest.window.label) limit, \(Int(tightest.window.remaining.rounded())) percent left")
        } else {
            parts.append("No usage data")
        }
        if needsApproval { parts.append("A session is waiting for an approval") }
        if limitAlert { parts.append("A limit is nearly used up or an account needs setup") }
        return parts.joined(separator: ". ")
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let frame = geo.frame(in: .global)
            let placement = controller.placement
            let dragging = controller.isDragging
            ZStack(alignment: .topLeading) {
                if dragging { hints(size) }
                if placement != .docked || (dragging && controller.dragSource == .docked) {
                    if controller.expanded && placement != .docked && !dragging { expandedPanel(size, side: placement) }
                    notch(size, placement: placement)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .onAppear { controller.bounds = frame }
            .onChange(of: frame) { _, new in controller.bounds = new }
        }
        .onChange(of: reduceMotion, initial: true) { _, new in controller.reduceMotion = new }
    }

    @ViewBuilder private func notch(_ size: CGSize, placement: TerminalUsageBarPlacement) -> some View {
        let dragging = controller.isDragging
        let fromNotch = dragging && controller.dragSource != .docked
        let target = controller.target
        let ghost = dragging && controller.dragSource == .docked
        // The notch follows the finger; over an edge it snaps to that edge, over the dock zone it rides under the finger.
        let side: TerminalUsageBarPlacement = dragging ? (target.map { $0.placement == .docked ? placement : $0.placement } ?? placement)
            : placement
        let width = TerminalUsageBarController.notchSize.width
        let resting = CGPoint(x: side == .left ? width / 2 : size.width - width / 2,
                              y: TerminalUsageBarController.y(forFraction: controller.fraction, in: size))
        let snapped = target.map { $0.placement != .docked } ?? false
        let point: CGPoint = {
            guard dragging, let drag = controller.dragPoint else { return resting }
            let y = TerminalUsageBarController.y(forFraction: TerminalUsageBarController.fraction(forY: drag.y, in: size), in: size)
            return snapped ? CGPoint(x: side == .left ? width / 2 : size.width - width / 2, y: y) : drag
        }()
        if !ghost || snapped {
            let badge = TerminalUsageNotchBadge(side: side == .docked ? .left : side, tightest: tightest?.window,
                                                label: tightest.map { "\($0.account.title), \($0.window.label)" } ?? "Usage",
                                                limitAlert: limitAlert, approval: needsApproval)
            badge
                .contentShape(Rectangle())
                .position(point)
                .animation(dragging ? nil : controller.animation, value: point)
                .allowsHitTesting(!ghost)
                .onTapGesture { withAnimation(controller.animation) { controller.expanded.toggle() } }
                .gesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .global)
                        .onChanged { if fromNotch || !dragging { controller.drag(to: $0.location, from: placement) } }
                        .onEnded { _ in controller.drop() }
                )
                .contextMenu {
                    Button("Dock to Sidebar", systemImage: "sidebar.left") { controller.move(to: .docked) }
                    Button("Move to Left Edge", systemImage: "rectangle.lefthalf.inset.filled") { controller.move(to: .left) }
                        .disabled(placement == .left)
                    Button("Move to Right Edge", systemImage: "rectangle.righthalf.inset.filled") { controller.move(to: .right) }
                        .disabled(placement == .right)
                }
                .accessibilityElement()
                .accessibilityLabel("Usage and actions")
                .accessibilityValue(value)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(controller.expanded ? "Closes the usage bar" : "Opens the usage bar")
                .accessibilityAction { controller.expanded.toggle() }
                .accessibilityAction(named: "Dock to Sidebar") { controller.move(to: .docked) }
                .accessibilityAction(named: "Move to Left Edge") { controller.move(to: .left) }
                .accessibilityAction(named: "Move to Right Edge") { controller.move(to: .right) }
                .accessibilityIdentifier("terminal-usage-notch")
                .help("Usage and actions")
        }
    }

    private func expandedPanel(_ size: CGSize, side: TerminalUsageBarPlacement) -> some View {
        let notchWidth = TerminalUsageBarController.notchSize.width
        let width = min(300, size.width - notchWidth - 24)
        let estimatedHeight: CGFloat = 130
        let centre = TerminalUsageBarController.y(forFraction: controller.fraction, in: size)
        let top = min(max(8, centre - estimatedHeight / 2), max(8, size.height - TerminalUsageBarController.bottomReserve - estimatedHeight))
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
                .onTapGesture { withAnimation(controller.animation) { controller.expanded = false } }
            panel
                .frame(width: width)
                .padding(.top, top)
                .padding(.leading, side == .left ? notchWidth - 4 : size.width - notchWidth - width - 20)
                .transition(.opacity.combined(with: .move(edge: side == .left ? .leading : .trailing)))
        }
        #if os(macOS)
        .onExitCommand { controller.expanded = false }
        #endif
    }

    private func hints(_ size: CGSize) -> some View {
        let target = controller.target?.placement
        return ZStack(alignment: .topLeading) {
            ForEach([TerminalUsageBarPlacement.left, .right], id: \.self) { side in
                let active = target == side
                RoundedRectangle(cornerRadius: 3)
                    .fill(UsageStyle.accent.opacity(active ? 0.55 : 0.12))
                    .frame(width: active ? 6 : 3, height: size.height - 32)
                    .padding(.top, 16)
                    .padding(.leading, side == .left ? 0 : size.width - (active ? 6 : 3))
            }
            if controller.dragSource != .docked {
                let active = target == .docked
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(UsageStyle.accent.opacity(active ? 0.9 : 0.35), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(UsageStyle.accent.opacity(active ? 0.18 : 0.05)))
                    .frame(width: min(size.width, 280) - 24, height: TerminalUsageBarController.dockHeight - 12)
                    .padding(.leading, 12)
                    .padding(.top, size.height - TerminalUsageBarController.dockHeight)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

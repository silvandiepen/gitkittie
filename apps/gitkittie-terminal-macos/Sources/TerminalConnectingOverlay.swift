import SwiftUI

/// The last screen seen of each session in this run, plain text, so a pane that is attaching (or attaching again) shows
/// what it showed before instead of an empty box.
@MainActor enum TerminalScreenBackdrop {
    private static var screens: [String: [String]] = [:]

    static func lines(for key: String) -> [String] { screens[key] ?? [] }

    static func store(_ lines: [String], for key: String) {
        if screens.count > 60, let drop = screens.keys.first(where: { $0 != key }) { screens[drop] = nil }
        screens[key] = lines
    }

    static func key(host: TerminalHost, session: TerminalSession) -> String {
        "\(host.id.uuidString)/\(session.socket)/\(session.id)/\(session.generation)"
    }

    /// A quick text capture of the session from the host, shown dimmed while the live attachment starts. A capture that
    /// fails only means the pane has no backdrop.
    static func refresh(host: TerminalHost, session: TerminalSession) async {
        do {
            let lines = try await TerminalHistory.load(host: host, session: session)
            guard !Task.isCancelled else { return }
            store(Array(lines.suffix(60)), for: key(host: host, session: session))
        } catch {
            TerminalLog.timing.info("no backdrop for \(session.name, privacy: .private): \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// What the pane shows while it is not attached: the last known screen, dimmed; a thin line sweeping along the top; and a
/// small pill that says what is happening (or what went wrong, with a Retry). It appears only after 300 ms, so a quick
/// attach never flashes it, and fades out over 200 ms.
struct TerminalConnectingOverlay: View {
    let hostName: String
    let sessionName: String
    let backdropKey: String
    let fontSize: Int
    /// The pane is not attached (and not showing chat).
    let active: Bool
    let reconnecting: Bool
    let problem: String?
    let retry: () -> Void
    /// The diagnosed cause once automatic retries have not worked: a card with actions instead of the pill.
    var card: TerminalProblem?
    var cardActions: [TerminalProblemAction] = []
    var perform: (TerminalProblemAction) -> Void = { _ in }

    @State private var visible = false
    @State private var slow = false
    @State private var backdrop: [String] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var label: String {
        if reconnecting { return "Reconnecting…" }
        return slow ? "Host busy, still trying…" : "Connecting…"
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            backdropText
            ProgressLine(reduceMotion: reduceMotion, running: visible)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if let card {
                TerminalProblemCard(problem: card, actions: cardActions, perform: perform)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                pill.padding(8)
            }
        }
        .opacity(visible || card != nil ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: visible)
        .allowsHitTesting((visible && problem != nil) || card != nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(visible ? Text("Connecting to \(sessionName) on \(hostName)") : Text(""))
        .accessibilityIdentifier("terminal-connecting")
        .task(id: active) { await follow(active: active) }
        .task(id: backdropKey) { backdrop = TerminalScreenBackdrop.lines(for: backdropKey) }
        .onChange(of: active) { _, now in
            if now { backdrop = TerminalScreenBackdrop.lines(for: backdropKey) }
        }
    }

    @ViewBuilder private var backdropText: some View {
        if !backdrop.isEmpty {
            Text(backdrop.joined(separator: "\n"))
                .font(.system(size: CGFloat(fontSize), design: .monospaced))
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .opacity(0.55)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func follow(active: Bool) async {
        guard active else {
            visible = false
            slow = false
            return
        }
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        visible = true
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        slow = true
    }

    @ViewBuilder private var pill: some View {
        if let problem {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                Text(problem).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Button("Retry", action: retry).buttonStyle(.borderless).fontWeight(.semibold)
            }
            .font(.caption)
            .foregroundStyle(.orange)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .frame(maxWidth: 420, alignment: .trailing)
        } else {
            HStack(spacing: 6) {
                PulsingDot(reduceMotion: reduceMotion)
                Text(label)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: label)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
    }
}

private struct PulsingDot: View {
    let reduceMotion: Bool
    @State private var on = false

    var body: some View {
        Circle()
            .fill(ConnectingAccent.color)
            .frame(width: 7, height: 7)
            .opacity(on ? 1 : 0.35)
            .scaleEffect(on || reduceMotion ? 1 : 0.8)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { on = true }
            }
    }
}

/// A 2 pt line in the accent colour that sweeps from left to right; with Reduce Motion it pulses gently instead.
private struct ProgressLine: View {
    let reduceMotion: Bool
    let running: Bool
    @State private var phase = false

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            Capsule()
                .fill(ConnectingAccent.color)
                .frame(width: reduceMotion ? width : max(40, width * 0.3), height: 2)
                .offset(x: reduceMotion ? 0 : (phase ? width : -width * 0.3))
                .opacity(reduceMotion ? (phase ? 0.9 : 0.25) : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
        }
        .frame(height: 2)
        .onChange(of: running, initial: true) { _, now in
            guard now else {
                phase = false
                return
            }
            withAnimation(reduceMotion ? .easeInOut(duration: 1.2).repeatForever(autoreverses: true)
                                       : .linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = true }
        }
    }
}

private enum ConnectingAccent {
    #if os(macOS)
    static let color = Theme.accent
    #else
    static let color = MobileTerminalTheme.accent
    #endif
}

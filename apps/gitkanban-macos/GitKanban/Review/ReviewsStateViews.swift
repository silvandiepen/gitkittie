import SwiftUI

/// Shown while the review inbox is read for the first time: the Tasks mark at work and a line
/// that changes every couple of seconds, so a slow remote board feels busy rather than empty.
struct ReviewsLoadingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let lines = [
        "Looking for reviews…",
        "Asking the agents what they made…",
        "Shuffling the screenshots…",
        "Checking every board for requests…",
        "Pawing through the pull requests…",
        "Fetching fresh pictures…",
        "Almost there…",
    ]

    @State private var index = 0

    var body: some View {
        VStack(spacing: 18) {
            TasksMark(animated: true)
                .frame(width: 72, height: 72)
                .foregroundStyle(.tint)
            Text(Self.lines[index])
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
                .id(index)
                .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                        removal: .move(edge: .top).combined(with: .opacity)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Looking for reviews")
        .task {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.2))
                withAnimation(.snappy(duration: 0.35)) { index = (index + 1) % Self.lines.count }
            }
        }
    }
}

/// Every request is decided: one calm, happy screen. The seal pops in with a small burst of
/// confetti once each time the screen appears, then sits still.
struct ReviewsAllClearView: View {
    /// There are requests, all decided (as opposed to no request ever made).
    let hasReviews: Bool
    var problem: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    @State private var burstStart: Date?

    private static let notes = [
        "Your agents are busy making the next thing.",
        "Time for a coffee.",
        "Inbox zero. Enjoy it while it lasts.",
        "Every request on your boards is decided.",
    ]
    @State private var note = ReviewsAllClearView.notes.randomElement() ?? ""

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                if let burstStart { ConfettiBurst(start: burstStart).frame(width: 260, height: 220) }
                Image(systemName: hasReviews ? "checkmark.seal.fill" : "tray")
                    .font(.system(size: 56))
                    .foregroundStyle(hasReviews ? AnyShapeStyle(.green.gradient) : AnyShapeStyle(.tertiary))
                    .symbolEffect(.bounce, value: shown)
                    .scaleEffect(shown ? 1 : 0.6)
                    .opacity(shown ? 1 : 0)
            }
            .frame(height: 120)
            Text(hasReviews ? "All clear" : "No review requests yet")
                .font(.title2.weight(.semibold))
            Text(hasReviews ? note : "When an agent asks you to look at something, it shows up here.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if let problem { Text(problem).foregroundStyle(.red).font(.callout) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.6)) { shown = true }
            if hasReviews, !reduceMotion { burstStart = .now }
        }
    }
}

/// A single burst of small coloured pieces flying out and falling, drawn for about a second and a half.
private struct ConfettiBurst: View {
    let start: Date
    private static let duration: TimeInterval = 1.6
    private static let colors: [Color] = [.green, .blue, .orange, .pink, .yellow, .purple]
    private static let pieces: [(angle: Double, speed: Double, spin: Double, size: Double, color: Int)] = {
        var generator = SystemRandomNumberGenerator()
        return (0..<36).map { _ in
            (Double.random(in: -.pi ... 0, using: &generator), Double.random(in: 70...150, using: &generator),
             Double.random(in: -6...6, using: &generator), Double.random(in: 4...8, using: &generator),
             Int.random(in: 0..<colors.count, using: &generator))
        }
    }()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: Date().timeIntervalSince(start) > Self.duration)) { timeline in
            let t = timeline.date.timeIntervalSince(start)
            Canvas { context, size in
                guard t < Self.duration else { return }
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let fade = max(0, 1 - t / Self.duration)
                for piece in Self.pieces {
                    let x = center.x + cos(piece.angle) * piece.speed * t * 1.4
                    let y = center.y + sin(piece.angle) * piece.speed * t * 1.4 + 160 * t * t
                    var pieceContext = context
                    pieceContext.opacity = fade
                    pieceContext.translateBy(x: x, y: y)
                    pieceContext.rotate(by: .radians(piece.spin * t))
                    let rect = CGRect(x: -piece.size / 2, y: -piece.size / 4, width: piece.size, height: piece.size / 2)
                    pieceContext.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(Self.colors[piece.color]))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

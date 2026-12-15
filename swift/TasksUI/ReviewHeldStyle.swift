import GitKittieKit
import SwiftUI

/// How an answer chosen and not sent yet looks wherever a review entry's status shows: purple
/// (the waiting accent is blue, decisions are green, red, orange and teal), always with the
/// paper-plane icon and the words "Answered · not sent", drawn dashed or outlined, so it never
/// relies on colour alone.
public enum ReviewHeldStyle {
    public static let color = Color.purple
    public static let symbol = "paperplane.fill"
    public static let title = "Answered · not sent"

    /// The pill's words for a held answer, short enough for one line: "Changes · not sent",
    /// "Approved · not sent".
    public static func pillTitle(_ status: ReviewStatus) -> String {
        (status == .changesRequested ? "Changes" : status.title) + " · not sent"
    }

    /// "1 answered, not sent" / "3 answered, not sent".
    public static func countLine(_ count: Int) -> String { "\(count) answered, not sent" }
}

/// A progress bar in two parts: what is answered and sent (solid) and what is answered and not
/// sent yet (purple with diagonal hatching, so it reads without colour), on a track.
public struct ReviewSplitBar: View {
    let total: Int
    let sent: Int
    let notSent: Int
    let sentColor: Color

    public init(total: Int, sent: Int, notSent: Int, sentColor: Color) {
        self.total = total
        self.sent = sent
        self.notSent = notSent
        self.sentColor = sentColor
    }

    public var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let unit = total > 0 ? width / CGFloat(total) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                HStack(spacing: 0) {
                    Rectangle().fill(sentColor).frame(width: unit * CGFloat(sent))
                    Rectangle().fill(ReviewHeldStyle.color.opacity(0.35))
                        .overlay { ReviewHatch().stroke(ReviewHeldStyle.color, lineWidth: 1.5) }
                        .clipped()
                        .frame(width: unit * CGFloat(notSent))
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(sent) of \(total) answered, \(notSent) answered and not sent")
    }
}

/// Diagonal lines across its rectangle.
struct ReviewHatch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = -rect.height
        while x < rect.width {
            path.move(to: CGPoint(x: x, y: rect.height))
            path.addLine(to: CGPoint(x: x + rect.height, y: 0))
            x += 5
        }
        return path
    }
}

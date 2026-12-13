import GitKanbanKit
import GitKittieKit
import SwiftUI

/// What shows when a review request is finished (everything answered and sent): a prominent
/// "Next Review" for the next request still waiting, and a smaller way back to the list. With
/// nothing else waiting it says "All caught up". The reviewer taps; nothing jumps on its own.
struct ReviewFinishedCard: View {
    /// The request that was finished.
    let title: String
    /// The next request waiting for the reviewer, `nil` when there is none.
    let next: ReviewRequest?
    var doneTitle = "Back to Reviews"
    var onNext: (ReviewRequest) -> Void
    var onDone: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56)).foregroundStyle(.green)
            VStack(spacing: 6) {
                Text(next == nil ? "All caught up" : "Review finished")
                    .font(.title2.weight(.bold))
                    .accessibilityIdentifier("reviewFinishedTitle")
                Text(next == nil ? "Nothing else is waiting for you." : "\(title) is answered and sent.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let next {
                Button { onNext(next) } label: {
                    VStack(spacing: 2) {
                        Label("Next Review", systemImage: "arrow.right.circle.fill")
                            .font(.headline)
                        Text(String(MarkdownPage.inline(next.title).characters))
                            .font(.footnote).lineLimit(1).opacity(0.85)
                    }
                    .frame(maxWidth: .infinity, minHeight: 56)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("reviewNextReview")
                Button(doneTitle, action: onDone)
                    .font(.subheadline)
                    .accessibilityIdentifier("reviewFinishedDone")
            } else {
                Button { onDone() } label: {
                    Text("Done").font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("reviewFinishedDone")
            }
        }
        .padding(24)
        .frame(maxWidth: 420)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reviewFinished")
    }
}

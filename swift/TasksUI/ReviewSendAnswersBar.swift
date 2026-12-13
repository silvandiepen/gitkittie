import GitKanbanKit
import GitKittieKit
import SwiftUI

/// The one button that sends the answers chosen in a request with more than one thing to
/// answer: "Send Answer" or "Send 3 Answers". It floats at the bottom of the request, rounded,
/// black with some opacity over a blur, and is hidden until something is chosen. Everything
/// chosen is written in one review write; when that fails the error shows here and the
/// choices stay.
struct ReviewSendAnswersBar: View {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    /// The screen already shows write errors elsewhere.
    var showsError = true
    /// After the answers were written.
    var onSent: () -> Void = {}
    @State private var sending = false

    var body: some View {
        let count = request.holdsAnswers && !model.isReadOnly(request) ? model.heldCount(request) : 0
        Group {
            if count > 0 { bar(count: count).transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.easeInOut(duration: 0.2), value: count > 0)
    }

    private func bar(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsError, let message = model.errorMessage {
                Text(message).font(.footnote).foregroundStyle(Color(red: 1, green: 0.55, blue: 0.5))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reviewSendError")
            }
            HStack(spacing: 12) {
                Text("\(count) chosen, not sent yet")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.75))
                    .lineLimit(2)
                    .accessibilityIdentifier("reviewHeldCount")
                Spacer(minLength: 8)
                Button("Clear") { model.clearHeld(request) }
                    .buttonStyle(.plain)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .disabled(sending)
                    .accessibilityIdentifier("reviewClearHeld")
                Button {
                    sending = true
                    Task {
                        let sent = await model.sendHeldAnswers(request)
                        sending = false
                        if sent { onSent() }
                    }
                } label: {
                    Group {
                        if sending { ProgressView().controlSize(.small) } else {
                            Label(count > 1 ? "Send \(count) Answers" : "Send Answer", systemImage: "paperplane.fill")
                        }
                    }
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 130, minHeight: 24)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(sending || model.isSaving)
                .accessibilityIdentifier("reviewSendAnswers")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.black.opacity(0.6))
        }
        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12)) }
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        .frame(maxWidth: 640)
        .padding(.horizontal, 14).padding(.bottom, 10)
        .frame(maxWidth: .infinity)
    }
}

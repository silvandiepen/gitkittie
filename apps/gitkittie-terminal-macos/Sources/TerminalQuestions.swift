import Foundation
import Observation
import SwiftUI

/// Questions Codex asked while it keeps working. Codex lists them above its prompt and shows them one at a time in a
/// panel that Shift+Left opens, which a phone keyboard cannot press, so the host opens it and types the answers.
/// The host reports them only while they are on Codex's screen, so the card and the sidebar badge follow it exactly.
struct TerminalQuestions: Codable, Hashable, Identifiable {
    struct Question: Codable, Hashable, Identifiable {
        let id: String
        let text: String
        let options: [String]
        /// An "Other" row or a text field takes a typed answer.
        let allows_text: Bool
    }

    let id: String
    let agent: String
    /// "closed": only the strip above the prompt shows. "open": the question panel is up.
    let panel: String
    let count: Int
    /// The open panel's question number ("1 of 2").
    let position: Int?
    /// Open: the question on screen. Closed: the whole batch when the host could read it from the transcript.
    let questions: [Question]

    var agentName: TerminalAgentName? { TerminalAgentName(rawValue: agent) }
    var isOpen: Bool { panel == "open" }
    var current: Question? { isOpen ? questions.first : nil }

    var headline: String {
        let name = agentName?.label ?? "The agent"
        return count == 1 ? "\(name) has a question" : "\(name) has \(count) questions"
    }

    /// What the notification says: the count only, never the question.
    var notificationBody: String { headline }

    var progress: String? {
        guard isOpen, let position, count > 1 else { return nil }
        return "Question \(position) of \(count)"
    }
}

extension TerminalSession {
    /// The questions this session shows, for a session the app can currently reach.
    func questions(reachable: Bool) -> TerminalQuestions? { reachable ? pending_questions : nil }
}

extension TerminalHTTP {
    struct QuestionsAnswer: Decodable {
        let session: TerminalSession
        let action: String
    }

    /// What to do with the questions: open the panel, put it away, skip the one shown, or answer it with an option
    /// (1-based) or typed text. This device must hold input on the session. The host sends keys only while the same
    /// questions are on Codex's screen, and replies once Codex has moved on.
    static func answerQuestions(_ session: TerminalSession, on host: TerminalHost, pendingID: String, action: String,
                                choice: Int? = nil, text: String? = nil) async throws -> QuestionsAnswer {
        guard var parts = URLComponents(url: host.endpoint("session-questions", session: session),
                                       resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.scheme = host.url.scheme
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        var body: [String: Any] = ["pending_id": pendingID, "action": action]
        if let choice { body["choice"] = choice }
        if let text { body["text"] = text }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await fetch(request, on: host)
    }
}

/// Progress and the last error of an answer being sent from a session's questions card.
@MainActor @Observable final class TerminalQuestionsModel {
    var busy: String?
    var error: String?
    var text = ""
    /// The answer that was taken, shown in the card while it leaves.
    var outcome: TerminalDockOutcome?
}

/// "Needs answer" in a sidebar row.
struct TerminalQuestionsBadge: View {
    var selected = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "questionmark.bubble.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange)
            Text("Needs answer").lineLimit(1).foregroundStyle(selected ? Color.white : Color.primary)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.orange.opacity(selected ? 0.24 : 0.15), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Needs answer")
        .accessibilityIdentifier("terminal-needs-answer")
    }
}

/// The questions pinned at the bottom of a session, like the approval card: the question, its options as buttons and
/// a field for a typed answer. Closed questions offer to open them, which is the Shift+Left Codex asks for.
struct TerminalQuestionsCard: View {
    enum Action: Equatable {
        case open, close, skip
        case option(Int)
        case text(String)
    }

    let questions: TerminalQuestions
    let model: TerminalQuestionsModel
    /// Why answering is not possible right now, if it is not.
    let unavailable: String?
    var outcome: TerminalDockOutcome?
    let perform: (Action) -> Void

    private var sending: Bool { model.busy != nil }
    private var trimmed: String { model.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let name = questions.agentName { TerminalAgentMark(name: name, size: 22) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(questions.headline).font(.subheadline.weight(.semibold)).lineLimit(2)
                    if let progress = questions.progress {
                        Text(progress).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if sending { ProgressView().controlSize(.small) }
            }
            if let outcome {
                TerminalDockOutcomeRow(outcome: outcome)
            } else {
                if let message = model.error ?? unavailable {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("terminal-questions-error")
                }
                if let question = questions.current { open(question) } else { closed }
            }
        }
        .terminalFloatingPanel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-questions-card")
    }

    @ViewBuilder private var closed: some View {
        ForEach(questions.questions) { question in
            Text(question.text).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        Button { perform(.open) } label: {
            Text(questions.count == 1 ? "Answer" : "Answer questions").frame(maxWidth: .infinity, minHeight: buttonHeight)
        }
        .buttonStyle(.borderedProminent)
        .disabled(sending || unavailable != nil)
        .accessibilityIdentifier("terminal-questions-open")
    }

    @ViewBuilder private func open(_ question: TerminalQuestions.Question) -> some View {
        Text(question.text).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("terminal-question-text")
        ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
            Button { perform(.option(index + 1)) } label: {
                Text(option).multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: buttonHeight, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .disabled(sending || unavailable != nil)
            .accessibilityIdentifier("terminal-question-option-\(index + 1)")
        }
        if question.allows_text {
            HStack(spacing: 6) {
                TextField(question.options.isEmpty ? "Your answer" : "Or type another answer", text: Bindable(model).text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendText)
                    .accessibilityIdentifier("terminal-question-text-field")
                Button("Send", action: sendText)
                    .buttonStyle(.borderedProminent)
                    .disabled(sending || unavailable != nil || trimmed.isEmpty)
                    .accessibilityIdentifier("terminal-question-send")
            }
        }
        HStack(spacing: 14) {
            Button("Skip") { perform(.skip) }.accessibilityIdentifier("terminal-question-skip")
            Button("Later") { perform(.close) }.accessibilityIdentifier("terminal-question-later")
            Spacer(minLength: 0)
        }
        #if os(macOS)
        .buttonStyle(.link)
        #else
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        #endif
        .font(.caption)
        .disabled(sending || unavailable != nil)
    }

    private var buttonHeight: CGFloat {
        #if os(iOS)
        34
        #else
        22
        #endif
    }

    private func sendText() {
        guard !trimmed.isEmpty, !sending, unavailable == nil else { return }
        perform(.text(trimmed))
    }
}

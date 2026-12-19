import Foundation
import SwiftUI

/// Why a pane cannot attach, found by asking the host rather than guessing from the error text.
enum TerminalProblemCause: Equatable {
    case hostBusy, unreachable, sessionEnded, notAllowed
}

enum TerminalProblemAction: Hashable {
    case tryAgain, keepTrying, openReadOnly, wake, hostSettings, restore, startNew, close, pairAgain
}

struct TerminalProblem: Equatable {
    let cause: TerminalProblemCause
    let title: String
    let detail: String
    /// The raw error, host and address, for the Details disclosure.
    let raw: String
    /// The session is in the host's list of ones that can be restored.
    var canRestore = false

    var icon: String {
        switch cause {
        case .hostBusy: "hourglass"
        case .unreachable: "wifi.exclamationmark"
        case .sessionEnded: "terminal"
        case .notAllowed: "lock.slash"
        }
    }
}

enum TerminalDiagnosis {
    /// What the quick check of the host found.
    enum Check {
        /// The host answered with its inventory after `seconds`.
        case answered(TerminalInventory, seconds: Double)
        /// The host answered with an error status, or did not answer (`status` nil, `urlError` set).
        case failed(status: Int?, urlError: URLError.Code?, text: String)
    }

    static let checkTimeout: TimeInterval = 3
    static let busySeconds = 1.5

    /// The cause worth telling the person about, or nil when the host is fine and the attachment simply needs another
    /// go (a host that restarted: the pane reconnects silently).
    static func classify(hostName: String, address: String, session: TerminalSession, attachError: String?,
                         check: Check) -> TerminalProblem? {
        let raw = "Host: \(hostName)\nAddress: \(address)\nSession: \(session.name)\nAttach: \(attachError ?? "none")"
        switch check {
        case .failed(let status, _, let text) where status == 401 || status == 403:
            return TerminalProblem(cause: .notAllowed, title: "This device isn’t allowed to open it",
                                   detail: "\(hostName) refused this device’s token.", raw: raw + "\nCheck: \(text)")
        case .failed(let status, let urlError, let text):
            if let status {
                return TerminalProblem(cause: .hostBusy, title: "\(hostName) is having trouble",
                                       detail: "It answered with HTTP \(status).", raw: raw + "\nCheck: \(text)")
            }
            let detail = urlError == .timedOut ? "Nothing answered within \(Int(checkTimeout)) seconds."
                : "The connection failed: \(text)"
            return TerminalProblem(cause: .unreachable, title: "Can’t reach \(hostName)", detail: detail,
                                   raw: raw + "\nCheck: \(text)")
        case .answered(let inventory, let seconds):
            guard inventory.sessions.contains(where: { $0.stableIdentity == session.stableIdentity }) else {
                let restorable = (inventory.recoverable ?? []).contains { $0.name == session.name }
                return TerminalProblem(cause: .sessionEnded, title: "\(session.name) has ended",
                                       detail: restorable ? "The host can bring it back." : "The host no longer lists it.",
                                       raw: raw + "\nCheck: answered in \(String(format: "%.1f", seconds)) s, session not listed",
                                       canRestore: restorable)
            }
            guard seconds >= busySeconds else { return nil }
            return TerminalProblem(cause: .hostBusy, title: "\(hostName) is very busy right now",
                                   detail: "It answered after \(String(format: "%.1f", seconds)) seconds.",
                                   raw: raw + "\nCheck: answered in \(String(format: "%.1f", seconds)) s")
        }
    }

    static func run(host: TerminalHost, session: TerminalSession, attachError: String?) async -> TerminalProblem? {
        let started = ContinuousClock.now
        let check: Check
        do {
            let inventory = try await TerminalHTTP.inventory(on: host, freshConnection: true, timeout: checkTimeout)
            let elapsed = started.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            check = .answered(inventory, seconds: seconds)
        } catch TerminalHostError.http(let status) {
            check = .failed(status: status, urlError: nil, text: "HTTP \(status)")
        } catch let error as URLError {
            check = .failed(status: nil, urlError: error.code, text: error.localizedDescription)
        } catch {
            check = .failed(status: nil, urlError: nil, text: error.localizedDescription)
        }
        return classify(hostName: host.name, address: host.url.absoluteString, session: session,
                        attachError: attachError, check: check)
    }
}

/// A calm card for a problem with a host or a session: an icon, the cause in one line, a line of detail, buttons that fit
/// the cause, and the raw error under Details.
struct TerminalProblemCard: View {
    let problem: TerminalProblem
    /// The actions this cause offers here, in order.
    let actions: [TerminalProblemAction]
    let perform: (TerminalProblemAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: problem.icon)
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(problem.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(problem.detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 6) { buttons }
            }
            DisclosureGroup("Details") {
                Text(problem.raw)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
        }
        .padding(14)
        .frame(maxWidth: 440, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-problem-card")
    }

    @ViewBuilder private var buttons: some View {
        ForEach(actions, id: \.self) { action in
            if action == actions.first {
                Button(label(action)) { perform(action) }.buttonStyle(.borderedProminent)
            } else {
                Button(label(action)) { perform(action) }.buttonStyle(.bordered)
            }
        }
    }

    private func label(_ action: TerminalProblemAction) -> String {
        switch action {
        case .tryAgain: "Try Again"
        case .keepTrying: "Keep Trying"
        case .openReadOnly: "Open Read-Only"
        case .wake: "Wake"
        case .hostSettings: "Host Settings"
        case .restore: "Restore"
        case .startNew: "Start New"
        case .close: "Close"
        case .pairAgain: "Pair Again"
        }
    }

    /// The buttons for a cause, given what this host and session allow.
    static func actions(for problem: TerminalProblem, canWake: Bool) -> [TerminalProblemAction] {
        switch problem.cause {
        case .hostBusy: [.tryAgain, .keepTrying, .openReadOnly]
        case .unreachable: [.tryAgain] + (canWake ? [.wake] : []) + [.hostSettings]
        case .sessionEnded: (problem.canRestore ? [.restore] : []) + [.startNew, .close]
        case .notAllowed: [.pairAgain, .hostSettings]
        }
    }
}

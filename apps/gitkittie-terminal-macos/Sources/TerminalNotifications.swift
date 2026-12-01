#if os(macOS)
import AppKit
import Foundation
import Observation
import UserNotifications

/// Posts a Mac notification when a session's agent starts needing the user or finishes a turn.
/// The text carries the session, host and agent names only, never conversation content.
@MainActor
@Observable final class TerminalNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TerminalNotifications()
    static let needsYouKey = "terminal.notifyNeedsYou"
    static let finishedKey = "terminal.notifyFinished"

    enum Kind: Equatable {
        case waitingForInput, needsAttention, finished
    }

    struct OpenRequest: Equatable {
        let hostID: UUID
        let identity: [String]
    }

    /// Set when a notification is clicked; the browser clears it once it has opened the session.
    var pendingOpen: OpenRequest?

    private var center: UNUserNotificationCenter { .current() }

    /// The one place that decides whether a state change is worth a notification.
    nonisolated static func kind(from old: TerminalAgentState?, to new: TerminalAgentState?) -> Kind? {
        guard let old, let new, old != new else { return nil }
        switch new {
        case .waitingForInput: return .waitingForInput
        case .needsAttention: return .needsAttention
        case .done: return old == .running ? .finished : nil
        case .running, .idle: return nil
        }
    }

    nonisolated static func identifier(hostID: UUID, identity: [String]) -> String {
        "terminal.session.\(hostID.uuidString).\(identity.joined(separator: "|"))"
    }

    /// Call once at launch so clicks on a notification that launched the app are delivered.
    func activate() { center.delegate = self }

    /// `previous` holds only live sessions from the last successful refresh; `current` the new live ones.
    func inventoryChanged(on host: TerminalHost, previous: [TerminalSession], current: [TerminalSession],
                          selected: SessionSelection?) {
        let old = Dictionary(previous.map { ($0.stableIdentity, $0) }, uniquingKeysWith: { first, _ in first })
        let defaults = UserDefaults.standard
        let wantsNeedsYou = defaults.object(forKey: Self.needsYouKey) as? Bool ?? true
        let wantsFinished = defaults.object(forKey: Self.finishedKey) as? Bool ?? true
        for session in current {
            let identifier = Self.identifier(hostID: host.id, identity: session.stableIdentity)
            let state = session.agentActivity?.state
            if state == .running { center.removeDeliveredNotifications(withIdentifiers: [identifier]) }
            if isWatching(session, on: host, selected: selected) {
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
                continue
            }
            guard let before = old[session.stableIdentity],
                  let kind = Self.kind(from: before.agentActivity?.state, to: state) else { continue }
            switch kind {
            case .waitingForInput, .needsAttention: guard wantsNeedsYou else { continue }
            case .finished: guard wantsFinished else { continue }
            }
            post(kind, session: session, host: host, identifier: identifier)
        }
    }

    private func isWatching(_ session: TerminalSession, on host: TerminalHost, selected: SessionSelection?) -> Bool {
        guard NSApp.isActive, selected == SessionSelection(hostID: host.id, session: session) else { return false }
        return NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized }
    }

    private func post(_ kind: Kind, session: TerminalSession, host: TerminalHost, identifier: String) {
        let agent = session.agentActivity?.name?.label ?? "The agent"
        let content = UNMutableNotificationContent()
        content.title = session.name
        content.subtitle = host.name
        content.body = switch kind {
        case .waitingForInput: "\(agent) is waiting for your answer"
        case .needsAttention: "\(agent) needs attention"
        case .finished: "\(agent) finished"
        }
        content.sound = .default
        content.userInfo = ["host": host.id.uuidString, "identity": session.stableIdentity]
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        Task {
            guard await authorized() else { return }
            try? await center.add(request)
        }
    }

    /// Asks the first time a notification would be posted. A refusal is final: nothing is asked or posted again.
    private func authorized() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return true
        case .notDetermined: return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        default: return false
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let host = (info["host"] as? String).flatMap(UUID.init(uuidString:)),
              let identity = info["identity"] as? [String] else { return }
        await MainActor.run {
            pendingOpen = OpenRequest(hostID: host, identity: identity)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
#endif

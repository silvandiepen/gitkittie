import Foundation
import Observation
import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Posts a notification when a session's agent starts needing the user: a permission request, a question, a limit
/// offer or a reply it waits for. These are the "Needs you" inbox's items, and only they notify (GITKITTIE-211): an item
/// notifies once, never when it was marked done or snoozed, and the notifications of one device (host) share a thread.
/// A finished agent is no longer news unless asked for in Settings.
/// The text carries the session, host and agent names only, never conversation content, commands or paths.
/// The Mac also tells about waiting and finished agents; a permission request is the same on the Mac and iOS.
@MainActor
@Observable final class TerminalNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TerminalNotifications()
    static let needsYouKey = "terminal.notifyNeedsYou"
    static let finishedKey = "terminal.notifyFinished"
    /// Items already announced on this device, by their inbox key, so none is announced twice.
    private static let announcedKey = "terminal.announcedInboxItems"
    private static let announcedLimit = 400
    static let approvalCategory = "terminal.approval"
    static let approveAction = "terminal.approval.approve"
    static let declineAction = "terminal.approval.decline"
    static let limitCategory = "terminal.limit"
    static let limitSwitchAction = "terminal.limit.switch"
    static let limitDismissAction = "terminal.limit.dismiss"

    enum Kind: Equatable {
        case waitingForInput, needsAttention, finished
    }

    struct OpenRequest: Equatable {
        let hostID: UUID
        let identity: [String]
    }

    /// An Approve or Decline tapped on a notification; the browser answers it once the host's sessions are known.
    struct AnswerRequest: Equatable {
        let hostID: UUID
        let identity: [String]
        let approvalID: String
        let approve: Bool
    }

    /// A Switch or Not Now tapped on a limit notification; the browser answers it once the host's sessions are known.
    struct LimitRequest: Equatable {
        let hostID: UUID
        let identity: [String]
        let switchNow: Bool
    }

    /// Set when a notification is clicked; the browser clears it once it has opened the session.
    var pendingOpen: OpenRequest?
    var pendingAnswer: AnswerRequest?
    var pendingLimit: LimitRequest?
    private var announcedItems: [String] = UserDefaults.standard.stringArray(forKey: TerminalNotifications.announcedKey) ?? []

    /// The notifications of one device (a host) stack under one thread.
    nonisolated static func thread(hostID: UUID) -> String { "terminal.host.\(hostID.uuidString)" }

    /// True the first time an item is announced. An item with no key (an older host sends no start time) is announced
    /// by the change that revealed it, as before.
    private func firstAnnouncement(of key: String?) -> Bool {
        guard let key else { return true }
        guard !announcedItems.contains(key) else { return false }
        announcedItems.append(key)
        if announcedItems.count > Self.announcedLimit { announcedItems.removeFirst(announcedItems.count - Self.announcedLimit) }
        UserDefaults.standard.set(announcedItems, forKey: Self.announcedKey)
        return true
    }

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

    /// A request is worth a notification when it is new for a session already known: not the first sight of it, and
    /// not one that was already there at the last refresh.
    nonisolated static func approvalIsNew(before: TerminalApproval?, now: TerminalApproval?, sessionKnown: Bool) -> Bool {
        guard sessionKnown, let now else { return false }
        return before?.id != now.id
    }

    /// Questions are worth a notification when they start: opening the panel or answering one of several is not news.
    nonisolated static func questionsAreNew(before: TerminalQuestions?, now: TerminalQuestions?, sessionKnown: Bool) -> Bool {
        sessionKnown && before == nil && now != nil
    }

    nonisolated static func questionsIdentifier(hostID: UUID, identity: [String]) -> String {
        "terminal.questions.\(hostID.uuidString).\(identity.joined(separator: "|"))"
    }

    /// An offer is worth a notification when it is new for a session already known: the first sight of it counts, a
    /// refresh that still shows it does not.
    nonisolated static func limitOfferIsNew(before: TerminalLimitSwitch?, now: TerminalLimitSwitch?, sessionKnown: Bool) -> Bool {
        guard sessionKnown, let now, now.state == "offer" else { return false }
        return before?.state != "offer" || before?.from != now.from || before?.to != now.to
    }

    nonisolated static func limitIdentifier(hostID: UUID, identity: [String]) -> String {
        "terminal.limit.\(hostID.uuidString).\(identity.joined(separator: "|"))"
    }

    nonisolated static func identifier(hostID: UUID, identity: [String]) -> String {
        "terminal.session.\(hostID.uuidString).\(identity.joined(separator: "|"))"
    }

    nonisolated static func approvalIdentifier(hostID: UUID, identity: [String]) -> String {
        "terminal.approval.\(hostID.uuidString).\(identity.joined(separator: "|"))"
    }

    /// Call once at launch so clicks and actions on a notification that launched the app are delivered.
    func activate() {
        center.delegate = self
        let approve = UNNotificationAction(identifier: Self.approveAction, title: "Approve", options: [.authenticationRequired])
        let decline = UNNotificationAction(identifier: Self.declineAction, title: "Decline",
                                           options: [.destructive, .authenticationRequired])
        let switchNow = UNNotificationAction(identifier: Self.limitSwitchAction, title: "Switch", options: [])
        let notNow = UNNotificationAction(identifier: Self.limitDismissAction, title: "Not Now", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.approvalCategory, actions: [approve, decline],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: Self.limitCategory, actions: [switchNow, notNow],
                                   intentIdentifiers: [], options: [])
        ])
    }

    /// `previous` holds only live sessions from the last successful refresh; `current` the new live ones.
    func inventoryChanged(on host: TerminalHost, previous: [TerminalSession], current: [TerminalSession],
                          selected: SessionSelection?, isPutAway: (String) -> Bool = { _ in false }) {
        let old = Dictionary(previous.map { ($0.stableIdentity, $0) }, uniquingKeysWith: { first, _ in first })
        let defaults = UserDefaults.standard
        let wantsNeedsYou = defaults.object(forKey: Self.needsYouKey) as? Bool ?? true
        #if os(macOS)
        let wantsFinished = defaults.object(forKey: Self.finishedKey) as? Bool ?? false
        #endif
        for session in current {
            let identifier = Self.identifier(hostID: host.id, identity: session.stableIdentity)
            let approvalID = Self.approvalIdentifier(hostID: host.id, identity: session.stableIdentity)
            let before = old[session.stableIdentity]
            let watching = isWatching(session, on: host, selected: selected)
            let limitID = Self.limitIdentifier(hostID: host.id, identity: session.stableIdentity)
            if let offer = session.limit_switch, offer.state == "offer" {
                // The banner on the open session is the offer already; a notification is for a session out of view.
                if watching {
                    center.removeDeliveredNotifications(withIdentifiers: [limitID])
                } else if wantsNeedsYou, Self.limitOfferIsNew(before: before?.limit_switch, now: offer, sessionKnown: before != nil),
                          !putAway(session, .limit, isPutAway), firstAnnouncement(of: TerminalInbox.key(for: session, kind: .limit)) {
                    postLimitOffer(offer, hit: session.limit_hit, session: session, host: host, identifier: limitID)
                }
            } else if before?.limit_switch?.state == "offer" {
                center.removeDeliveredNotifications(withIdentifiers: [limitID])
            }
            // A switch the host made by itself is in the inbox's Handled tier: it needs nobody, so it does not notify.
            if let approval = session.pending_approval {
                // The request itself is the news: the generic waiting or attention notice would only repeat it.
                if watching {
                    center.removeDeliveredNotifications(withIdentifiers: [identifier, approvalID])
                } else if wantsNeedsYou, Self.approvalIsNew(before: before?.pending_approval, now: approval,
                                                             sessionKnown: before != nil),
                          !putAway(session, .approval, isPutAway), firstAnnouncement(of: TerminalInbox.key(for: session, kind: .approval)) {
                    postApproval(approval, session: session, host: host, identifier: approvalID)
                }
                continue
            }
            // A request that is gone, however it was answered, leaves nothing to tap.
            if before?.pending_approval != nil { center.removeDeliveredNotifications(withIdentifiers: [approvalID]) }
            let questionsID = Self.questionsIdentifier(hostID: host.id, identity: session.stableIdentity)
            if let asked = session.pending_questions {
                if watching {
                    center.removeDeliveredNotifications(withIdentifiers: [identifier, questionsID])
                } else if wantsNeedsYou, Self.questionsAreNew(before: before?.pending_questions, now: asked,
                                                              sessionKnown: before != nil),
                          !putAway(session, .question, isPutAway), firstAnnouncement(of: TerminalInbox.key(for: session, kind: .question)) {
                    postQuestions(asked, session: session, host: host, identifier: questionsID)
                }
                continue
            }
            if before?.pending_questions != nil { center.removeDeliveredNotifications(withIdentifiers: [questionsID]) }
            #if os(macOS)
            let state = session.agentActivity?.state
            if state == .running { center.removeDeliveredNotifications(withIdentifiers: [identifier]) }
            if watching {
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
                continue
            }
            guard let before,
                  let kind = Self.kind(from: before.agentActivity?.state, to: state) else { continue }
            switch kind {
            case .waitingForInput:
                guard wantsNeedsYou, !putAway(session, .waiting, isPutAway),
                      firstAnnouncement(of: TerminalInbox.key(for: session, kind: .waiting)) else { continue }
            case .needsAttention:
                guard wantsNeedsYou, !putAway(session, .attention, isPutAway),
                      firstAnnouncement(of: TerminalInbox.key(for: session, kind: .attention)) else { continue }
            case .finished: guard wantsFinished else { continue }
            }
            post(kind, session: session, host: host, identifier: identifier)
            #endif
        }
    }

    private func putAway(_ session: TerminalSession, _ kind: TerminalInboxKind, _ isPutAway: (String) -> Bool) -> Bool {
        TerminalInbox.key(for: session, kind: kind).map(isPutAway) ?? false
    }

    private func isWatching(_ session: TerminalSession, on host: TerminalHost, selected: SessionSelection?) -> Bool {
        guard selected == SessionSelection(hostID: host.id, session: session) else { return false }
        #if os(macOS)
        return NSApp.isActive && NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized }
        #else
        return UIApplication.shared.applicationState == .active
        #endif
    }

    private func userInfo(host: TerminalHost, session: TerminalSession) -> [String: Any] {
        ["host": host.id.uuidString, "identity": session.stableIdentity]
    }

    private func postApproval(_ approval: TerminalApproval, session: TerminalSession, host: TerminalHost, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = session.name
        content.subtitle = host.name
        content.body = approval.notificationBody
        content.sound = .default
        content.categoryIdentifier = Self.approvalCategory
        content.userInfo = userInfo(host: host, session: session).merging(["approval": approval.id]) { $1 }
        content.threadIdentifier = Self.thread(hostID: host.id)
        #if os(iOS)
        content.interruptionLevel = .timeSensitive
        #endif
        schedule(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    private func postQuestions(_ asked: TerminalQuestions, session: TerminalSession, host: TerminalHost, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = session.name
        content.subtitle = host.name
        content.body = asked.notificationBody
        content.sound = .default
        content.userInfo = userInfo(host: host, session: session)
        content.threadIdentifier = Self.thread(hostID: host.id)
        #if os(iOS)
        content.interruptionLevel = .timeSensitive
        #endif
        schedule(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    private func postLimitOffer(_ offer: TerminalLimitSwitch, hit: TerminalLimitHit?, session: TerminalSession,
                                host: TerminalHost, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = session.name
        content.subtitle = host.name
        let name = offer.from_title ?? hit?.title ?? "The account"
        content.body = "\(name) hit its \(hit?.windowName ?? "limit") · Continue on \(offer.to_title ?? "another account")?"
        content.sound = .default
        content.categoryIdentifier = Self.limitCategory
        content.userInfo = userInfo(host: host, session: session)
        content.threadIdentifier = Self.thread(hostID: host.id)
        #if os(iOS)
        content.interruptionLevel = .timeSensitive
        #endif
        schedule(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    func clearLimit(hostID: UUID, identity: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: [Self.limitIdentifier(hostID: hostID, identity: identity)])
    }

    /// Tells the user an Approve or Decline from a notification did not go through, and why.
    func postAnswerFailure(_ reason: String, sessionName: String, hostName: String, hostID: UUID, identity: [String]) {
        let content = UNMutableNotificationContent()
        content.title = sessionName
        content.subtitle = hostName
        content.body = "Couldn’t answer the request. \(reason)"
        content.sound = .default
        content.userInfo = ["host": hostID.uuidString, "identity": identity]
        content.threadIdentifier = Self.thread(hostID: hostID)
        schedule(UNNotificationRequest(identifier: Self.approvalIdentifier(hostID: hostID, identity: identity) + ".failure",
                                       content: content, trigger: nil))
    }

    func clearApproval(hostID: UUID, identity: [String]) {
        let base = Self.approvalIdentifier(hostID: hostID, identity: identity)
        center.removeDeliveredNotifications(withIdentifiers: [base, base + ".failure"])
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
        content.userInfo = userInfo(host: host, session: session)
        content.threadIdentifier = Self.thread(hostID: host.id)
        schedule(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    private func schedule(_ request: UNNotificationRequest) {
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

    // Main-actor isolated (not nonisolated): the system's completion handler behind these async methods
    // is called where the method finishes, and UIKit aborts when a tapped notification's handler runs
    // off the main thread (the same crash Tasks had).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let host = (info["host"] as? String).flatMap(UUID.init(uuidString:)),
              let identity = info["identity"] as? [String] else { return }
        let approval = info["approval"] as? String
        let action = response.actionIdentifier
        if let approval, action == Self.approveAction || action == Self.declineAction {
            pendingAnswer = AnswerRequest(hostID: host, identity: identity, approvalID: approval,
                                          approve: action == Self.approveAction)
            return
        }
        if action == Self.limitSwitchAction || action == Self.limitDismissAction {
            pendingLimit = LimitRequest(hostID: host, identity: identity, switchNow: action == Self.limitSwitchAction)
            return
        }
        guard action == UNNotificationDefaultActionIdentifier else { return }
        pendingOpen = OpenRequest(hostID: host, identity: identity)
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        #endif
    }
}

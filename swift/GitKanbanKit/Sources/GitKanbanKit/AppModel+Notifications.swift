import Foundation
import GitKittieKit
#if canImport(UserNotifications)
import UserNotifications
#endif
#if canImport(os)
import os
#endif

private let notificationLog = Logger(subsystem: "app.hakobs.gitkanban", category: "notifications")

// Notifications: a review request that newly needs an answer, and (when asked for) cards
// that are new or moved on a board. Review requests on a repo with instant notifications
// arrive as pushes from the relay (AppModel+Push.swift). The app also notices them itself,
// as the fallback: when it is open, on its regular checks, and on iOS whenever the system
// grants a background refresh. What it found before, and what a push already announced, is
// remembered, so each thing is announced once. A request's `notify:` sets how loudly:
// urgent is time-sensitive, silent only counts on the badge.

enum NotificationCategory {
    static let reviews = "gitkanban.reviews"
    static let board = "gitkanban.board"
    static let newBoard = "gitkanban.newBoard"
}

#if canImport(UserNotifications)
/// Receives taps on notifications and shows banners while the app is in front.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    /// A notification about reviews was tapped; with the request it names, when it names one.
    let onOpenReviews: @MainActor (PushedReview?) -> Void
    /// A push about a request is being shown while the app is in front.
    let onPushShown: @MainActor (PushedReview) -> Void

    init(onOpenReviews: @escaping @MainActor (PushedReview?) -> Void, onPushShown: @escaping @MainActor (PushedReview) -> Void) {
        self.onOpenReviews = onOpenReviews
        self.onPushShown = onPushShown
    }

    // Both run on the main actor: the system's completion handler behind these async methods is
    // called where the method finishes, and UIKit aborts (state restoration snapshot assertion)
    // when a tapped notification's handler is called off the main thread.
    @MainActor
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        if notification.request.trigger is UNPushNotificationTrigger,
           let review = PushedReview(userInfo: notification.request.content.userInfo) {
            onPushShown(review)
        }
        return [.banner, .list, .sound]
    }

    @MainActor
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        if let review = PushedReview(userInfo: content.userInfo) {
            onOpenReviews(review)
        } else if content.categoryIdentifier == NotificationCategory.reviews {
            onOpenReviews(nil)
        }
    }
}
#else
/// Linux (the `tasks` tool on a server) has no notification centre: nothing is ever routed.
final class NotificationRouter {}
#endif

extension AppModel {
    private static let reviewsKey = "gitkanban.notify.reviews"
    private static let boardsKey = "gitkanban.notify.boards"
    private static let knownReviewsKey = "gitkanban.notify.knownReviews"
    private static let announcedChangesKey = "gitkanban.notify.announcedChanges"

    private func setting(_ key: String, default fallback: Bool) -> Bool {
        _ = notificationSettingsVersion
        return (defaults.object(forKey: key) as? Bool) ?? fallback
    }

    private func set(_ key: String, _ value: Bool) {
        defaults.set(value, forKey: key)
        notificationSettingsVersion += 1
    }

    /// Tell me when a review request needs an answer. Off also stops instant notifications.
    public var notifiesReviews: Bool {
        get { setting(Self.reviewsKey, default: true) }
        set { set(Self.reviewsKey, newValue); Task { await reviewNotificationsDidChange() } }
    }

    /// Tell me when cards are new or moved on a board.
    public var notifiesBoardChanges: Bool {
        get { setting(Self.boardsKey, default: false) }
        set { set(Self.boardsKey, newValue) }
    }

    /// Whether anything is switched on that needs the app to keep checking.
    public var wantsBackgroundChecks: Bool { notificationRouter != nil && (notifiesReviews || notifiesBoardChanges || iconBadge != .off) }

    /// Called once by the app at launch: from here on notifications can be posted and
    /// their taps are handled.
    public func startNotifications() async {
        guard notificationRouter == nil else { return }
        #if canImport(UserNotifications)
        let router = NotificationRouter(
            onOpenReviews: { [weak self] review in
                guard let self else { return }
                if let review { Task { await self.openPushedReview(review) } } else { self.wantsReviews = true }
            },
            onPushShown: { [weak self] review in
                self?.notePushAnnounced(review)
                Task { await self?.checkForNews(force: true) }
            })
        notificationRouter = router
        UNUserNotificationCenter.current().delegate = router
        await refreshNotificationPermission()
        notificationLog.info("started; permission \(String(describing: self.notificationsAllowed), privacy: .public), boards \(self.addedRepos.count)")
        // Ask as soon as there is something to notify about (a signed-in board), not only
        // once a review request happens to be open: without the answer no push registers.
        if notificationsAllowed == nil, notifiesReviews, !addedRepos.isEmpty { await requestNotificationPermission() }
        else if notificationsAllowed == true { await updateBadge(); await registerForReviewPushes() }
        #endif
    }

    public func refreshNotificationPermission() async {
        guard notificationRouter != nil else { return }
        #if canImport(UserNotifications)
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch status {
        case .notDetermined: notificationsAllowed = nil
        case .denied: notificationsAllowed = false
        default: notificationsAllowed = true
        }
        #endif
    }

    /// Ask the system for permission (it asks the user once; after a "no" only the
    /// system's settings can change it).
    @discardableResult
    public func requestNotificationPermission() async -> Bool {
        guard notificationRouter != nil else { return false }
        #if canImport(UserNotifications)
        let granted: Bool
        do {
            granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            notificationLog.info("requestAuthorization returned \(granted)")
        } catch {
            notificationLog.error("requestAuthorization failed: \(error.localizedDescription, privacy: .public)")
            granted = false
        }
        await refreshNotificationPermission()
        if granted { await updateBadge(); await registerForReviewPushes() }
        return granted
        #else
        return false
        #endif
    }

    private func post(title: String, body: String, category: String, id: String,
                      level: ReviewNotify = .normal, userInfo: [AnyHashable: Any] = [:]) async {
        guard notificationRouter != nil, notificationsAllowed == true else {
            notificationLog.info("not posting \(id, privacy: .public): permission \(String(describing: self.notificationsAllowed), privacy: .public)")
            return
        }
        #if canImport(UserNotifications)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = category
        content.threadIdentifier = category
        content.userInfo = userInfo
        // Urgent breaks through Focus (the Time Sensitive Notifications entitlement).
        content.interruptionLevel = level == .urgent ? .timeSensitive : .active
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            notificationLog.info("posted \(id, privacy: .public)")
        } catch {
            notificationLog.error("posting \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        #endif
    }

    func notifyAgentUpdate(_ kind: AgentUpdate.Kind, board: String, text: String, id: String) async {
        guard (kind == .question && notifiesReviews) || (kind == .blocked && notifiesBoardChanges) else { return }
        await post(title: "\(board): agent \(kind.rawValue)", body: text, category: NotificationCategory.reviews, id: "agent-update|\(id)")
    }

    /// Which of the open requests have not been announced yet, given what was known.
    /// `known == nil` is the very first look: everything there is the starting point.
    static func newlyOpen(_ open: [String], known: [String]?) -> [String] {
        guard let known else { return [] }
        let seen = Set(known)
        return open.filter { !seen.contains($0) }
    }

    /// What a request asks of the reviewer, for a notification: "3 items to review",
    /// "2 questions to answer", "1 item and 1 question waiting".
    nonisolated static func waitingLine(_ summary: ReviewSummary) -> String {
        let items = summary.pendingItems, questions = summary.unanswered, checks = summary.pendingChecks
        if questions == 0, checks == 0 { return "\(items) item\(items == 1 ? "" : "s") to review" }
        if items == 0, checks == 0 { return "\(questions) question\(questions == 1 ? "" : "s") to answer" }
        if items == 0, questions == 0 { return "\(checks) page\(checks == 1 ? "" : "s") to check" }
        return "\(summary.waitingDescription) waiting"
    }

    /// Which newly open requests the app should announce itself: not silent ones, not ones
    /// below the level asked for, and not ones a push (`pushed`, notification ids) or an
    /// earlier notification still on screen (`delivered`) already told about.
    static func toAnnounce(_ requests: [ReviewRequest], pushed: Set<String>, delivered: Set<String>,
                           announces: (ReviewNotify) -> Bool) -> [ReviewRequest] {
        requests.filter { request in
            let id = reviewNotificationID(repo: request.origin, folder: request.folder)
            return announces(request.notify) && !pushed.contains(id) && !delivered.contains(id)
        }
    }

    /// The inbox was loaded: announce requests that newly need an answer.
    func reviewInboxDidLoad() async {
        let open = openReviewRequests
        let ids = open.map { $0.ref.id }
        let wasFirstLook = defaults.stringArray(forKey: Self.knownReviewsKey) == nil
        let fresh = Set(Self.newlyOpen(ids, known: defaults.stringArray(forKey: Self.knownReviewsKey)))
        defaults.set(ids, forKey: Self.knownReviewsKey)
        guard notificationRouter != nil else { return }
        // The first requests found are the moment to ask: there is something to be told about.
        if notificationsAllowed == nil, notifiesReviews { await requestNotificationPermission() }
        notificationLog.info("inbox loaded: \(open.count) open, \(fresh.count) new, first look \(wasFirstLook)")
        await updateBadge()
        guard notifiesReviews, !fresh.isEmpty else { return }
        #if canImport(UserNotifications)
        let delivered = Set(await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.identifier))
        #else
        let delivered = Set<String>()
        #endif
        let requests = Self.toAnnounce(open.filter { fresh.contains($0.ref.id) }, pushed: Set(pushAnnounced),
                                       delivered: delivered, announces: announces)
        guard !requests.isEmpty else { return }
        func board(_ request: ReviewRequest) -> String {
            reviewInbox.first { $0.repoID == request.origin && $0.requests.contains { $0.folder == request.folder } }?.boardName ?? "Review"
        }
        if requests.count <= 3 {
            for request in requests {
                // The same id as the relay's push for it, and what a tap needs to open it.
                let pushed = PushedReview(repo: request.origin, folder: request.folder, id: request.id,
                                          board: board(request), level: request.notify)
                await post(title: "\(board(request)): \(request.title)",
                           body: request.question ?? Self.waitingLine(request.summary),
                           category: NotificationCategory.reviews,
                           id: reviewNotificationID(repo: request.origin, folder: request.folder),
                           level: request.notify, userInfo: pushed.userInfo)
            }
        } else {
            let boards = Set(requests.map(board)).sorted().joined(separator: ", ")
            await post(title: "\(requests.count) new review requests", body: boards,
                       category: NotificationCategory.reviews, id: "reviews|\(Date().timeIntervalSince1970)",
                       level: requests.contains { $0.notify == .urgent } ? .urgent : .normal)
        }
    }

    /// Board summaries were refreshed: announce boards with more new or moved cards than
    /// was last announced. Opening a board resets its count, and with it what was announced.
    func boardSummariesDidRefresh() async {
        var announced = (defaults.dictionary(forKey: Self.announcedChangesKey) as? [String: Int]) ?? [:]
        let firstLook = defaults.object(forKey: Self.announcedChangesKey) == nil
        for repo in addedRepos {
            for board in repo.boards {
                let key = "\(repo.id)|\(board.folder)"
                guard let changed = boardSummaries[key]?.changed else { continue }
                let before = announced[key] ?? 0
                announced[key] = changed
                if !firstLook, notifiesBoardChanges, changed > before {
                    await post(title: board.name, body: "\(changed) task\(changed == 1 ? " is" : "s are") new or moved since you last looked",
                               category: NotificationCategory.board, id: "board|\(key)")
                }
            }
        }
        defaults.set(announced, forKey: Self.announcedChangesKey)
    }

    /// One round of looking for news, for the app's regular checks and background refresh.
    /// `force` is for a push that says there is news: it skips the minimum spacing between rounds.
    public func checkForNews(force: Bool = false) async {
        guard rateLimitResetAt.map({ $0 <= Date() }) ?? true else { return }
        // Asked twice at once (two timers, a timer and a push), low on the host's call budget,
        // or this device has used much of it: once, less often, or not until it resets.
        guard !(await shouldSkipBackgroundRefresh(force: force)) else { return }
        lastNewsCheckAt = Date()
        notificationLog.info("checking for news")
        if addedRepos.isEmpty { await restoreForSharing() }
        // The icon's task counts come from the same listings.
        if notifiesBoardChanges || iconBadge == .changedTasks || iconBadge == .status { await refreshBoardSummaries() }
        await loadReviewInbox()
        await refreshBoardSuggestions()
    }

    /// A new board in a repository that is already added: opening the app asks whether to add it.
    func postNewBoard(_ suggestion: BoardSuggestion) async {
        await post(title: "New board: \(suggestion.name)",
                   body: "\(suggestion.repoName) has a new board. Open Tasks to add it.",
                   category: NotificationCategory.newBoard, id: "newBoard.\(suggestion.id)")
    }
}

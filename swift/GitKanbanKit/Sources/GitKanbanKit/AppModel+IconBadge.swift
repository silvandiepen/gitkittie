import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif

// The number on the app icon (the Dock icon on the Mac): what it counts is a choice, and it
// follows what the app knows as soon as that changes, not only after a full reload. Review
// counts come from the review inbox; task counts from the boards' listings (the home screen's
// summaries), so they are as fresh as the last look at each board.

/// What the app icon counts.
public enum IconBadge: String, CaseIterable, Identifiable, Sendable {
    /// Review requests with something waiting for you.
    case reviews
    /// Items and questions waiting for you, over all requests.
    case reviewItems
    /// Tasks that are new or moved since you last opened their board.
    case changedTasks
    /// Tasks in one status (a lane by its name, on every board that has it).
    case status
    case off

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .reviews: return "Reviews waiting"
        case .reviewItems: return "Review items waiting"
        case .changedTasks: return "New and moved tasks"
        case .status: return "Tasks in a status"
        case .off: return "Nothing"
        }
    }
}

extension AppModel {
    private static let iconBadgeKey = "gitkanban.badge.kind"
    private static let iconBadgeStatusKey = "gitkanban.badge.status"
    /// The earlier on/off setting: off carries over as `.off`.
    private static let legacyBadgeKey = "gitkanban.notify.badge"

    /// What the app icon counts. Default: reviews waiting for you.
    public var iconBadge: IconBadge {
        get {
            _ = notificationSettingsVersion
            if let raw = defaults.string(forKey: Self.iconBadgeKey), let kind = IconBadge(rawValue: raw) { return kind }
            return defaults.object(forKey: Self.legacyBadgeKey) as? Bool == false ? .off : .reviews
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.iconBadgeKey)
            notificationSettingsVersion += 1
            if newValue == .status, iconBadgeStatus == nil { iconBadgeStatus = iconBadgeStatuses.first }
            badgeInputsChanged()
        }
    }

    /// The lane name counted with `.status`.
    public var iconBadgeStatus: String? {
        get { _ = notificationSettingsVersion; return defaults.string(forKey: Self.iconBadgeStatusKey) }
        set {
            defaults.set(newValue, forKey: Self.iconBadgeStatusKey)
            notificationSettingsVersion += 1
            badgeInputsChanged()
        }
    }

    /// The statuses to choose from: the active lanes of every added board, by name.
    public var iconBadgeStatuses: [String] {
        var names: [String] = []
        for summary in boardSummaries.values.sorted(by: { $0.total > $1.total }) {
            for lane in summary.active where !names.contains(lane.name) { names.append(lane.name) }
        }
        if let chosen = iconBadgeStatus, !names.contains(chosen) { names.append(chosen) }
        return names
    }

    /// The number the icon shows now.
    public var iconBadgeCount: Int {
        Self.iconBadgeCount(iconBadge, inbox: reviewInbox, boards: Array(boardSummaries.values), status: iconBadgeStatus)
    }

    public nonisolated static func iconBadgeCount(_ kind: IconBadge, inbox: [BoardReviews], boards: [BoardSummary],
                                                  status: String?) -> Int {
        switch kind {
        case .reviews: return inbox.reduce(0) { $0 + $1.open.count }
        case .reviewItems: return inbox.reduce(0) { $0 + $1.pending }
        case .changedTasks: return boards.reduce(0) { $0 + $1.changed }
        case .status:
            guard let status else { return 0 }
            return boards.reduce(0) { total, board in
                total + board.active.filter { $0.name.caseInsensitiveCompare(status) == .orderedSame }.reduce(0) { $0 + $1.count }
            }
        case .off: return 0
        }
    }

    /// Something the count depends on changed: set the icon again (only when the number differs).
    func badgeInputsChanged() {
        guard notificationRouter != nil else { return }
        Task { await updateBadge() }
    }

    func updateBadge() async {
        guard notificationRouter != nil, notificationsAllowed == true else { return }
        #if canImport(UserNotifications)
        let count = iconBadgeCount
        guard count != shownBadgeCount else { return }
        do {
            try await UNUserNotificationCenter.current().setBadgeCount(count)
            shownBadgeCount = count
        } catch {
            shownBadgeCount = nil
        }
        #endif
    }
}

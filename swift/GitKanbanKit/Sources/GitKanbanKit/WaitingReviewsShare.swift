import Foundation
import os

/// How many reviews wait on the person, published for GitKittie Terminal, which shows them under "Needs you".
///
/// A tiny JSON file `{"count": 3, "updated_at": 1766000000}` in an App Group both apps belong to: the number and a
/// time, nothing else (no board, card or person). Terminal reads it without network and opens
/// `gitkittie-tasks://reviews` when its entry is clicked. The count is `pendingReviewTotal`, the one the Reviews row
/// shows. Decision: `apps/gitkanban-macos/docs/decisions/GITKITTIE-214.md`.
public struct WaitingReviewsShare: Codable, Equatable, Sendable {
    public var count: Int
    /// Epoch seconds the count was written.
    public var updated_at: Int

    public static let fileName = "reviews-waiting.json"
    /// macOS: a team-prefixed group works without a provisioning profile.
    public static let macGroup = "38MGF83L2L.app.hakobs.gitkittie.shared"
    /// iOS: the group must be in both apps' provisioning profiles.
    public static let iosGroup = "group.app.hakobs.gitkittie.shared"

    public static var groupID: String {
        #if os(macOS)
        macGroup
        #else
        iosGroup
        #endif
    }

    /// The group's folder, nil when this build is not in the group.
    public static var groupDirectory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    public init(count: Int, updated_at: Int) {
        self.count = count
        self.updated_at = updated_at
    }

    /// Writes the count into `directory`. Atomic, so Terminal never reads half a file.
    public static func write(count: Int, now: Date = .now, to directory: URL) throws {
        let data = try JSONEncoder().encode(WaitingReviewsShare(count: max(0, count), updated_at: Int(now.timeIntervalSince1970)))
        try data.write(to: directory.appendingPathComponent(fileName), options: .atomic)
    }

    public static func read(from directory: URL) -> WaitingReviewsShare? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(WaitingReviewsShare.self, from: data)
    }
}

extension AppModel {
    private static let shareLog = Logger(subsystem: "app.hakobs.gitkanban", category: "ReviewsForTerminal")

    /// Puts the waiting count where Terminal reads it, when it changed since the last write. Not before the inbox has
    /// been looked at: an empty list at launch is "not known yet", not "nothing waits".
    ///
    /// On the Mac it is also announced as a distributed notification (the count as the notification's object; a
    /// sandboxed app may not send userInfo), so a running Terminal updates at once and does not depend on the group
    /// file alone. Terminal asks with `askName` when it starts; Tasks answers with the count it knows.
    func publishWaitingReviews() {
        guard hasLoadedReviewInbox || isLoadingReviewInbox else { return }
        let count = pendingReviewTotal
        guard count != publishedReviewCount else { return }
        publishedReviewCount = count
        #if os(macOS)
        WaitingReviewsShare.announce(count)
        #endif
        guard let directory = WaitingReviewsShare.groupDirectory else {
            Self.shareLog.error("No container for App Group \(WaitingReviewsShare.groupID, privacy: .public); the count is not written")
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try WaitingReviewsShare.write(count: count, to: directory)
            Self.shareLog.info("Wrote \(count) waiting reviews for Terminal")
        } catch {
            Self.shareLog.error("Could not write the count for Terminal: \(error.localizedDescription, privacy: .public)")
        }
    }

    #if os(macOS)
    /// Answers Terminal's "how many?" with the count Tasks knows (nothing before the first look).
    func listenForTerminalAsking() {
        DistributedNotificationCenter.default().addObserver(forName: WaitingReviewsShare.askName, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.hasLoadedReviewInbox else { return }
                WaitingReviewsShare.announce(self.pendingReviewTotal)
            }
        }
    }
    #endif
}

#if os(macOS)
extension WaitingReviewsShare {
    /// Tasks → Terminal: the count, as the object string.
    public static let countName = Notification.Name("app.hakobs.gitkittie.reviews.count")
    /// Terminal → Tasks: please announce the count.
    public static let askName = Notification.Name("app.hakobs.gitkittie.reviews.ask")

    static func announce(_ count: Int) {
        DistributedNotificationCenter.default().postNotificationName(countName, object: String(max(0, count)), userInfo: nil, deliverImmediately: true)
    }
}
#endif

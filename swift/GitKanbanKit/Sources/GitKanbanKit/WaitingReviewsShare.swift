import Foundation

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
    /// Puts the waiting count where Terminal reads it, when it changed since the last write. Not before the inbox has
    /// been looked at: an empty list at launch is "not known yet", not "nothing waits".
    func publishWaitingReviews() {
        guard hasLoadedReviewInbox || isLoadingReviewInbox else { return }
        let count = pendingReviewTotal
        guard count != publishedReviewCount, let directory = WaitingReviewsShare.groupDirectory else { return }
        do {
            try WaitingReviewsShare.write(count: count, to: directory)
            publishedReviewCount = count
        } catch {
            publishedReviewCount = nil
        }
    }
}

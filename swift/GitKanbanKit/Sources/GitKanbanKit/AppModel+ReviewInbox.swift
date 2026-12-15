import Foundation
import GitKittieKit

// Reviews across every board in the app, not only the open one: the home screen says
// how many are waiting and they can be worked through in one go.

/// One board's review requests.
public struct BoardReviews: Identifiable, Sendable, Equatable {
    public var repoID: String
    public var boardFolder: String
    public var boardName: String
    public var icon: String?
    public var color: String?
    /// The board's users, to record decisions under the reviewer's name there.
    public var users: [User]
    /// The board's lanes, to say where a review action moves a card ("move PETS-1 to Testing").
    public var lanes: [Lane] = []
    public var requests: [ReviewRequest]
    /// Who you are on this board (a user id), `nil` when nobody: what is counted as yours.
    public var me: String?

    public var id: String { "\(repoID)|\(boardFolder)" }
    /// Entries waiting for a decision or an answer, in requests for you (or for everyone).
    public var pending: Int { mine.reduce(0) { $0 + $1.summary.pending } }
    /// Requests for you with at least one entry waiting.
    public var open: [ReviewRequest] { mine.filter { $0.summary.pending > 0 } }
    /// Requests for you, or for everyone.
    public var mine: [ReviewRequest] { requests.filter { $0.isFor(me) } }
}

extension AppModel {
    /// Items waiting for a decision, over all boards.
    public var pendingReviewTotal: Int { reviewInbox.reduce(0) { $0 + $1.pending } }

    /// Requests with something waiting, over all boards: those with a due date first, the
    /// soonest on top, then newest first ("Review All" starts with what is due, then with what
    /// was asked last).
    public var openReviewRequests: [ReviewRequest] { Self.inboxOrder(reviewInbox.flatMap(\.open)) }

    /// Requests newest first, by `requested_at`. Ones without a date go last, in the order
    /// they came in.
    public nonisolated static func newestFirst(_ requests: [ReviewRequest]) -> [ReviewRequest] {
        requests.enumerated().sorted { a, b in
            switch (BoardProgress.date(a.element.requestedAt), BoardProgress.date(b.element.requestedAt)) {
            case let (x?, y?) where x != y: return x > y
            case (.some, .none): return true
            case (.none, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// How many decided requests a board lists under "Show decided requests" until its
    /// "Show all" is chosen.
    public nonisolated static let decidedShownPerBoard = 5

    /// One board's requests as the review list shows them: every waiting request; decided ones
    /// only with `showDecided`, and then the newest `decidedShownPerBoard` unless `showAll`.
    /// `keep` (the open request) is always listed. `hiddenDecided` is what "Show all" adds.
    public nonisolated static func reviewListSlice(_ requests: [ReviewRequest], showDecided: Bool, showAll: Bool,
                                                   keep: ReviewRef? = nil) -> (requests: [ReviewRequest], hiddenDecided: Int) {
        let decided = requests.filter { $0.summary.pending == 0 }
        guard showDecided else {
            return (requests.filter { $0.summary.pending > 0 || $0.ref == keep }, 0)
        }
        guard !showAll, decided.count > decidedShownPerBoard else { return (requests, 0) }
        let newest = Set(newestFirst(decided).prefix(decidedShownPerBoard).map(\.ref))
        let shown = requests.filter { $0.summary.pending > 0 || newest.contains($0.ref) || $0.ref == keep }
        let shownDecided = shown.filter { $0.summary.pending == 0 }.count
        return (shown, decided.count - shownDecided)
    }

    /// When a board's latest waiting request was made, to put the board with the newest on top.
    nonisolated static func newestOpenDate(_ board: BoardReviews) -> Date {
        board.open.compactMap { BoardProgress.date($0.requestedAt) }.max() ?? .distantPast
    }

    /// What the home screen's Reviews row says under its title, so it is clear whether the
    /// inbox is still loading, being refreshed, empty, or up to date.
    public nonisolated static func reviewRowStatus(loading: Bool, loaded: Bool, hasReviews: Bool, waiting: Int,
                                                   checkedAt: Date?, now: Date = .now) -> String {
        if loading { return loaded ? "Checking for new reviews…" : "Loading reviews…" }
        guard loaded else { return "Not checked yet" }
        let state = waiting > 0 ? "\(waiting) waiting for you"
            : hasReviews ? "Nothing is waiting for you" : "No review requests"
        guard let checkedAt else { return state }
        return "\(state) · checked \(checkedTime(checkedAt, now: now))"
    }

    /// "just now", "10:42", or "9 Dec, 10:42" for an earlier day.
    public nonisolated static func checkedTime(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        if Calendar.current.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    /// Whether any board has review requests at all (decided ones included).
    public var hasReviews: Bool { reviewInbox.contains { !$0.requests.isEmpty } }

    /// Changes whenever a board is added or removed: what the inbox is loaded for.
    public var reviewInboxKey: String {
        addedRepos.flatMap { repo in repo.boards.map { "\(repo.id)|\($0.folder)" } }.joined(separator: "\n")
    }

    /// Reload what review screens show: the open board's requests and the inbox.
    public func refreshReviews() async {
        if board != nil { await loadReviews() }
        await loadReviewInbox()
    }

    /// Load every added board's review requests. Boards are read side by side; one that
    /// cannot be read is left out rather than failing the rest.
    public func loadReviewInbox() async {
        await ProviderAccess.$feature.withValue(.reviewInbox) { await loadReviewInboxFromSources() }
    }

    private func loadReviewInboxFromSources() async {
        guard !isLoadingReviewInbox else { return }
        isLoadingReviewInbox = true
        defer { isLoadingReviewInbox = false; hasLoadedReviewInbox = true; reviewInboxCheckedAt = .now }

        var loaded: [(Int, BoardReviews)] = []
        var legacyAsked = Set<String>()
        let previous = Dictionary(reviewInbox.map { ($0.id, $0) }, uniquingKeysWith: { _, recent in recent })
        let openBoardAtStart = openReviewBoardKey
        let openRequestsAtStart = Dictionary(reviews.map { ($0.ref, $0) }, uniquingKeysWith: { _, recent in recent })
        let paused = rateLimitResetAt.map { $0 > .now } == true
        await withTaskGroup(of: (Int, BoardReviews)?.self) { group in
            var index = 0
            for repo in addedRepos {
                for board in repo.boards {
                    let position = index
                    index += 1
                    let id = "\(repo.id)|\(board.folder)"
                    if paused && !repo.kind.isFolder {
                        if let kept = previous[id] { loaded.append((position, kept)) }
                        continue
                    }
                    guard let source = source(for: repo) else { continue }
                    let repoID = repo.id, boardFolder = board.folder, name = board.name, icon = board.icon, color = board.color
                    let legacyAbsent = legacyReviewAbsentUntil[id].map { $0 > Date() } == true
                    let legacySource = legacyAbsent ? nil : projectAssetsReviewSource(for: repo)
                    if legacySource != nil { legacyAsked.insert(id) }
                    group.addTask {
                        let (_, config) = await RemoteBoardStore.loadEffectiveConfig(source: source, folder: boardFolder)
                        guard let folder = Review.reviewFolder(config.reviewPath, projectFolder: boardFolder) else { return nil }
                        let requests = Self.inboxOrder(await Self.loadBoardReviews(source: source, legacySource: legacySource,
                                                                                  projectFolder: boardFolder, primaryFolder: folder).map { request -> ReviewRequest in
                            var request = request
                            request.origin = repoID
                            return request
                        })
                        return (position, BoardReviews(
                            repoID: repoID, boardFolder: boardFolder, boardName: name,
                            icon: icon, color: color, users: config.users, lanes: config.lanes, requests: requests))

                    }
                }
            }
            for await result in group { if let result { loaded.append(result) } }
        }
        // Remember which boards have nothing in the old folder, so the next rounds leave it alone.
        for (_, board) in loaded where legacyAsked.contains(board.id) {
            if board.requests.contains(where: { $0.sourceHint == .projectAssets }) { legacyReviewAbsentUntil[board.id] = nil }
            else { legacyReviewAbsentUntil[board.id] = Date().addingTimeInterval(Self.legacyReviewAbsenceWindow) }
        }
        if providerAPIWarning != nil {
            loaded = loaded.map { position, board in
                (position, board.requests.isEmpty ? previous[board.id] ?? board : board)
            }
        }
        // The badge and request rows use the inbox, while the open board also has a
        // copy for card details. Publish the same fresh requests to both.
        if providerAPIWarning == nil || activeRepo?.kind.isFolder == true,
           let openBoardAtStart, openBoardAtStart == openReviewBoardKey,
           let index = loaded.firstIndex(where: { $0.1.id == openBoardAtStart }) {
            let current = Dictionary(reviews.map { ($0.ref, $0) }, uniquingKeysWith: { _, recent in recent })
            let fresh = loaded[index].1.requests.compactMap { request -> ReviewRequest? in
                // Keep a decision or removal made while the inbox was being read.
                let before = openRequestsAtStart[request.ref]
                let now = current[request.ref]
                return before == now ? request : now
            }
            loaded[index].1.requests = fresh
            let refreshed = Set(fresh.map(\.ref))
            reviews = Self.inboxOrder(fresh + reviews.filter { !refreshed.contains($0.ref) })
        }
        // Boards with something waiting first, the one asked most recently on top, then in
        // sidebar order.
        reviewInbox = loaded.sorted { a, b in
            let ap = a.1.pending > 0, bp = b.1.pending > 0
            if ap != bp { return ap }
            let ad = Self.newestOpenDate(a.1), bd = Self.newestOpenDate(b.1)
            return ad != bd ? ad > bd : a.0 < b.0
        }.map(\.1).filter { !$0.requests.isEmpty }
        refreshReviewOwners()
        await reviewInboxDidLoad()
    }
}

// MARK: - What comes next

extension ReviewRequest {
    /// The request a reviewer goes to after finishing `ref`: the first one still waiting for an
    /// answer that follows it in `ordered` (the inbox list's order, finished ones included so
    /// `ref` keeps its place), else the first waiting one before it. `nil` when nothing else
    /// waits. `ref` itself, requests with nothing waiting, and those `isAnswerable` rules out
    /// (someone else's) are skipped.
    public nonisolated static func nextWaiting(
        after ref: ReviewRef, in ordered: [ReviewRequest],
        isAnswerable: (ReviewRequest) -> Bool = { _ in true }
    ) -> ReviewRequest? {
        let candidates = ordered.enumerated().filter { _, request in
            request.ref != ref && request.problem == nil && request.summary.pending > 0 && isAnswerable(request)
        }
        guard let place = ordered.firstIndex(where: { $0.ref == ref }) else { return candidates.first?.element }
        return (candidates.first { $0.offset > place } ?? candidates.first)?.element
    }
}

extension AppModel {
    /// A request with nothing waiting and nothing chosen but not sent.
    public func isReviewFinished(_ request: ReviewRequest) -> Bool {
        request.problem == nil && request.summary.pending == 0 && heldCount(request) == 0
    }

    /// The next request still waiting for you after `ref`, in the order of the review inbox
    /// (everything the For me / Everyone filter shows, someone else's left out).
    public func nextWaitingReview(after ref: ReviewRef) -> ReviewRequest? {
        let ordered = Self.inboxOrder(shownReviews(reviewInbox.flatMap(\.requests)))
        return ReviewRequest.nextWaiting(after: ref, in: ordered, isAnswerable: { !isReadOnly($0) })
    }
}

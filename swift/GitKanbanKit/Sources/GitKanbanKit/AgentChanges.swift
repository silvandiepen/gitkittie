import Foundation
import GitKittieKit

// `wait_for_changes`: what an agent that listens to a board gets. The app has no event feed
// for a board's files (the source is a git repository or a folder, read on demand), so a
// change is what two reads of the board disagree about: a card that was not there, a card in
// another lane, a card whose text differs, a longer activity log, a review request that is
// new or has something the reviewer decided. The cursor an agent holds is the compact state
// of the last read (per card: lane, a digest of its content, the number of activity entries;
// per review request: a digest and what waits for the agent), so it needs no memory in the
// app: it works after the app restarted and in the Linux tool, which runs this in-process.

/// What a change is.
public enum BoardChangeEvent: String, CaseIterable, Sendable {
    case cardCreated = "card_created"
    case cardMoved = "card_moved"
    case cardUpdated = "card_updated"
    case cardDeleted = "card_deleted"
    /// An entry was added to a card's activity log (that is where comments live).
    case activity
    case reviewCreated = "review_created"
    /// The reviewer decided or answered something, or commented, that the agent has not handled.
    case reviewDecided = "review_decided"

    /// `comment` is accepted for `activity`.
    public static func parse(_ raw: String) -> BoardChangeEvent? {
        let word = raw.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "-", with: "_")
        if word == "comment" || word == "comments" || word == "card_activity" { return .activity }
        return BoardChangeEvent(rawValue: word)
    }
}

/// One thing that changed on the board.
public struct BoardChange: Equatable, Sendable {
    public var event: BoardChangeEvent
    public var card: String?
    public var title: String?
    public var lane: String?
    public var from: String?
    public var request: String?
    /// New activity entries (activity), the request's counts (review events).
    public var entries: [String] = []
    public var toHandle: Int?

    public var dictionary: [String: Any] {
        var out: [String: Any] = ["event": event.rawValue]
        if let card { out["card"] = card }
        if let title { out["title"] = title }
        if let lane { out["lane"] = lane }
        if let from { out["from"] = from }
        if let request { out["request"] = request }
        if !entries.isEmpty { out["entries"] = entries }
        if let toHandle { out["to_handle"] = toHandle }
        return out
    }
}

/// The state of a board at one read, and the cursor made of it.
public struct BoardChangeState: Equatable, Sendable {
    public struct Card: Equatable, Sendable {
        public var lane: String
        public var digest: String
        public var activity: Int
    }

    public struct Review: Equatable, Sendable {
        public var digest: String
        public var toHandle: Int
    }

    public var cards: [String: Card] = [:]
    public var reviews: [String: Review] = [:]

    // MARK: Hashing

    /// FNV-1a, 64 bit: stable across runs and machines (Swift's `hashValue` is not).
    static func digest(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16).padding(toLength: 16, withPad: "0", startingAt: 0).prefix(10).description
    }

    /// What of a card's text is its content: not `updated_at` and `status` (every write sets the
    /// first, a move sets the second: they would make every change look like an edit) and not the
    /// activity log (its own event). `activity` is the log's entries, oldest first.
    static func content(of text: String) -> (content: String, activity: [String]) {
        var lines = text.components(separatedBy: "\n")
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            let kept = lines[1..<end].filter { !$0.hasPrefix("updated_at:") && !$0.hasPrefix("status:") }
            lines = [lines[0]] + kept + lines[end...]
        }
        var activity: [String] = []
        if let heading = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## activity log" }) {
            let end = lines[(heading + 1)...].firstIndex { $0.hasPrefix("## ") || $0.hasPrefix("# ") } ?? lines.count
            for line in lines[(heading + 1)..<end] {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") { activity.append(String(trimmed.dropFirst(2))) }
            }
            lines.removeSubrange(heading..<end)
        }
        let content = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (content, activity)
    }

    // MARK: Cursor

    /// Everything in the state, in one string: a check that a cursor is whole.
    private var fingerprint: String {
        cards.keys.sorted().map { "c|\($0)|\(cards[$0]!.lane)|\(cards[$0]!.digest)|\(cards[$0]!.activity)" }.joined(separator: "\n")
            + "\n" + reviews.keys.sorted().map { "r|\($0)|\(reviews[$0]!.digest)|\(reviews[$0]!.toHandle)" }.joined(separator: "\n")
    }

    /// An opaque string: `1.` and base64url JSON. The time it was made at is in it (`t`).
    public func cursor(at date: Date) -> String {
        let object: [String: Any] = [
            "t": Int(date.timeIntervalSince1970),
            "d": Self.digest(fingerprint),
            "c": cards.mapValues { [$0.lane, $0.digest, $0.activity] as [Any] },
            "r": reviews.mapValues { [$0.digest, $0.toHandle] as [Any] },
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        let encoded = data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "1." + encoded
    }

    public struct InvalidCursor: Error, Equatable { public var reason: String }

    /// The state and the time a cursor holds.
    public static func parse(cursor raw: String) throws -> (state: BoardChangeState, at: Date) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("1.") else { throw InvalidCursor(reason: "not a cursor from this tool") }
        var base64 = text.dropFirst(2).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let time = object["t"] as? Int, let check = object["d"] as? String,
              let cards = object["c"] as? [String: [Any]], let reviews = object["r"] as? [String: [Any]] else {
            throw InvalidCursor(reason: "cannot be read")
        }
        var state = BoardChangeState()
        for (id, value) in cards {
            guard value.count == 3, let lane = value[0] as? String, let digest = value[1] as? String, let activity = value[2] as? Int else {
                throw InvalidCursor(reason: "a card entry is malformed")
            }
            state.cards[id] = Card(lane: lane, digest: digest, activity: activity)
        }
        for (id, value) in reviews {
            guard value.count == 2, let digest = value[0] as? String, let toHandle = value[1] as? Int else {
                throw InvalidCursor(reason: "a review entry is malformed")
            }
            state.reviews[id] = Review(digest: digest, toHandle: toHandle)
        }
        guard digest(state.fingerprint) == check else { throw InvalidCursor(reason: "is damaged (its check does not match)") }
        return (state, Date(timeIntervalSince1970: TimeInterval(time)))
    }
}

/// What the current read knows beyond the cursor's state, for describing changes.
struct BoardChangeRead {
    var state = BoardChangeState()
    var titles: [String: String] = [:]
    var laneNames: [String: String] = [:]
    var activity: [String: [String]] = [:]
    var reviewTitles: [String: String] = [:]
    var reviewCards: [String: String] = [:]
}

extension BoardChangeState {
    /// The changes from `old` to what `read` found, cards by id then requests by id.
    static func changes(from old: BoardChangeState, to read: BoardChangeRead) -> [BoardChange] {
        var out: [BoardChange] = []
        func laneName(_ id: String) -> String { read.laneNames[id] ?? id }
        let now = read.state
        for id in now.cards.keys.sorted() {
            let card = now.cards[id]!
            let title = read.titles[id]
            guard let before = old.cards[id] else {
                out.append(BoardChange(event: .cardCreated, card: id, title: title, lane: laneName(card.lane)))
                continue
            }
            if before.lane != card.lane {
                out.append(BoardChange(event: .cardMoved, card: id, title: title, lane: laneName(card.lane), from: laneName(before.lane)))
            }
            // A shorter log (entries removed) is an edit too, but one event is enough.
            if before.digest != card.digest || card.activity < before.activity {
                out.append(BoardChange(event: .cardUpdated, card: id, title: title, lane: laneName(card.lane)))
            }
            if card.activity > before.activity {
                let entries = Array((read.activity[id] ?? []).suffix(card.activity - before.activity).suffix(5))
                out.append(BoardChange(event: .activity, card: id, title: title, lane: laneName(card.lane), entries: entries))
            }
        }
        for id in old.cards.keys.sorted() where now.cards[id] == nil {
            out.append(BoardChange(event: .cardDeleted, card: id, lane: laneName(old.cards[id]!.lane)))
        }
        for id in now.reviews.keys.sorted() {
            let review = now.reviews[id]!
            let base = BoardChange(event: .reviewCreated, card: read.reviewCards[id], title: read.reviewTitles[id], request: id, toHandle: review.toHandle)
            guard let before = old.reviews[id] else {
                out.append(base)
                continue
            }
            if review.toHandle > before.toHandle {
                var change = base
                change.event = .reviewDecided
                out.append(change)
            }
        }
        return out
    }

    /// Changes that are about `card` (an id or file name) and of one of `events`.
    static func filter(_ changes: [BoardChange], card: String?, events: Set<BoardChangeEvent>?) -> [BoardChange] {
        let wanted = card?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: ".md", with: "")
        return changes.filter { change in
            if let events, !events.contains(change.event) { return false }
            guard let wanted, !wanted.isEmpty else { return true }
            let id = (change.card ?? "").lowercased()
            return id == wanted || (!id.isEmpty && wanted.hasPrefix(id + "-"))
        }
    }
}

extension AgentBoard {
    /// Read the board as it is now: every card and every review request.
    func readChangeState() async throws -> BoardChangeRead {
        try await BoardReadPass.$startedAt.withValue(ProcessInfo.processInfo.systemUptime) {
            let shell = try await shell()
            var read = BoardChangeRead()
            for lane in shell.config.lanes { read.laneNames[lane.id] = lane.name }
            for lane in shell.config.lanes where !lane.folder.isEmpty {
                let names = (shell.listing.files[lane.id] ?? []).sorted()
                guard !names.isEmpty else { continue }
                let directory = [folder, lane.folder].filter { !$0.isEmpty }.joined(separator: "/")
                let texts = try await texts(in: directory, names: names)
                for name in names {
                    // A card that cannot be read now must not look deleted: stop, the caller reads again.
                    guard let text = texts[name] else { throw AgentBoardError("Could not read \(name); try again.") }
                    let id = AgentCardText.value(text, "id") ?? String(name.dropLast(name.hasSuffix(".md") ? 3 : 0))
                    let (content, activity) = BoardChangeState.content(of: text)
                    read.state.cards[id] = .init(lane: lane.id, digest: BoardChangeState.digest(content), activity: activity.count)
                    read.titles[id] = BoardStore.parseCard(text: text, fileName: name, fieldSource: nil).fields.title
                    read.activity[id] = activity
                }
            }
            for review in (try? await listReviews(state: "all", card: nil)) ?? [] {
                guard let id = review["request"] as? String else { continue }
                var handle = review["to_handle"] as? Int ?? 0
                if review["comments_to_handle"] as? Bool == true { handle += 1 }
                let data = (try? JSONSerialization.data(withJSONObject: review, options: [.sortedKeys])) ?? Data()
                read.state.reviews[id] = .init(digest: BoardChangeState.digest(String(decoding: data, as: UTF8.self)), toHandle: handle)
                read.reviewTitles[id] = review["title"] as? String
                read.reviewCards[id] = review["card"] as? String
            }
            return read
        }
    }

    /// Wait for changes since `since` (a cursor from an earlier call) and return them with the
    /// next cursor. Without a cursor it returns at once with one and no changes: the board's
    /// state now is the point to listen from. Returns without changes when `timeout` passes.
    public func waitForChanges(card: String?, since: String?, events: Set<BoardChangeEvent>?, timeout: TimeInterval,
                               interval: TimeInterval = 15) async throws -> [String: Any] {
        let baseline: BoardChangeState?
        if let since, !since.trimmingCharacters(in: .whitespaces).isEmpty {
            do { baseline = try BoardChangeState.parse(cursor: since).state } catch let failure as BoardChangeState.InvalidCursor {
                throw AgentBoardError("\"since\" \(failure.reason). Call wait_for_changes without it to get a new cursor.")
            }
        } else {
            baseline = nil
        }
        let deadline = now().addingTimeInterval(timeout)
        while true {
            let read = try await readChangeState()
            let cursor = read.state.cursor(at: now())
            guard let baseline else {
                return ["cursor": cursor, "changes": [] as [Any], "initial": true, "timed_out": false]
            }
            let found = BoardChangeState.filter(BoardChangeState.changes(from: baseline, to: read), card: card, events: events)
            if !found.isEmpty {
                return ["cursor": cursor, "changes": found.map(\.dictionary), "initial": false, "timed_out": false]
            }
            if now() >= deadline {
                return ["cursor": cursor, "changes": [] as [Any], "initial": false, "timed_out": true]
            }
            try await Task.sleep(nanoseconds: UInt64(max(1, min(interval, deadline.timeIntervalSince(now()))) * 1_000_000_000))
        }
    }
}

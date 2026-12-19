import Foundation

// The "Needs you" inbox (GITKITTIE-211): one list of everything that waits on the person, across every paired host.
// Items are derived from what each host's inventory already reports per session. The host adds `since` (when each
// kind of wait began) and stores the shared done / later state (`host/inbox.py`). This file holds the pure parts: the
// item, its tier, the key shared state is stored under, the builder, the snooze time and the host calls.

/// What an item is waiting for.
enum TerminalInboxKind: String, Equatable {
    case approval, question, waiting, attention, limit, error
    case running, finished, switched

    /// The kind as the host names it in `since` and in item keys.
    var hostKind: String {
        switch self {
        case .approval: "approval"
        case .question: "questions"
        case .waiting: "state:waiting-for-input"
        case .attention: "state:needs-attention"
        case .limit: "limit_hit"
        case .error: "error"
        case .running: "state:running"
        case .finished: "state:done"
        case .switched: "switch"
        }
    }

    var icon: String {
        switch self {
        case .approval: "hand.raised.fill"
        case .question: "questions.bubble.fill"
        case .waiting: "keyboard"
        case .attention: "exclamationmark.circle.fill"
        case .limit: "gauge.with.dots.needle.100percent"
        case .error: "exclamationmark.triangle.fill"
        case .running: "bolt"
        case .finished: "checkmark.circle"
        case .switched: "arrow.triangle.swap"
        }
    }

    /// Whether a reply typed into the item can be drafted by a model.
    var canDraft: Bool { self == .waiting || self == .question }
}

enum TerminalInboxTier: Int, Equatable {
    case needsYou, inProgress, handled
}

struct TerminalInboxItem: Identifiable, Equatable {
    /// Unique across hosts: the host's id and the shared key.
    var id: String { "\(host.id.uuidString)|\(key)" }
    /// What the host stores done and later under: restore chain, kind and the time the wait began.
    let key: String
    let host: TerminalHost
    let session: TerminalSession?
    let recovery: RecoverableTerminalSession?
    let kind: TerminalInboxKind
    let tier: TerminalInboxTier
    let reason: String
    let since: Date?
    /// The session can be reached to answer in it right now.
    let reachable: Bool
    /// The host stores done and later, so they can be set on this item.
    let canMark: Bool

    var sessionName: String { session?.name ?? recovery?.name ?? "Session" }
    var agent: TerminalAgentName? { session?.agentActivity?.name ?? session?.agent_name.flatMap(TerminalAgentName.init(rawValue:)) }
}

/// What a host reports, as the builder needs it.
struct TerminalInboxSource {
    let host: TerminalHost
    let sessions: [TerminalSession]
    let recoverable: [RecoverableTerminalSession]
    /// The host stores shared inbox state (an older host does not).
    let shared: Bool
    let canAttach: (TerminalSession) -> Bool
}

enum TerminalInbox {
    static let separator = "\u{1E}"
    /// Finished agents older than this are not listed as handled; they are just idle sessions.
    static let finishedShownFor: TimeInterval = 3 * 24 * 3600
    static let switchShownFor: TimeInterval = 24 * 3600

    static func key(session: String, kind: TerminalInboxKind, since: TimeInterval?) -> String {
        [session, kind.hostKind, String(Int(since ?? 0))].joined(separator: separator)
    }

    /// The key for one kind of wait of a session, nil when the session shows no such wait or the host sent no start time.
    static func key(for session: TerminalSession, kind: TerminalInboxKind) -> String? {
        guard let since = session.since?[kind.hostKind] else { return nil }
        return key(session: session.folderKey, kind: kind, since: since)
    }

    /// Tomorrow at 08:00 in the person's calendar and time zone.
    static func tomorrowMorning(after now: Date, calendar: Calendar = .current) -> Date {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86_400)
        return calendar.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) ?? tomorrow.addingTimeInterval(8 * 3600)
    }

    static func items(from sources: [TerminalInboxSource], now: Date = .now) -> [TerminalInboxItem] {
        sources.flatMap { items(from: $0, now: now) }
    }

    static func items(from source: TerminalInboxSource, now: Date = .now) -> [TerminalInboxItem] {
        var result: [TerminalInboxItem] = []
        for session in source.sessions where !session.isLogin && session.job_id == nil {
            let reachable = source.canAttach(session)
            func add(_ kind: TerminalInboxKind, _ tier: TerminalInboxTier, _ reason: String, since: TimeInterval? = nil) {
                let began = since ?? session.since?[kind.hostKind]
                result.append(TerminalInboxItem(
                    key: key(session: session.folderKey, kind: kind, since: began), host: source.host, session: session,
                    recovery: nil, kind: kind, tier: tier, reason: reason,
                    since: began.map { Date(timeIntervalSince1970: $0) }, reachable: reachable,
                    canMark: source.shared && began != nil))
            }
            let approval = session.pending_approval, questions = session.pending_questions
            if let approval { add(.approval, .needsYou, approval.headline) }
            if let questions { add(.question, .needsYou, questions.headline) }
            // A limit whose reset time has passed is over, even while the host still shows the old message.
            if let hit = session.limit_hit, !Self.limitHasReset(hit, now: now) {
                let offer = session.limit_switch
                let name = offer?.from_title ?? hit.title ?? "The account"
                switch offer?.state {
                case "automatic":
                    add(.limit, .handled, "\(name) hit its \(hit.windowName); continuing on \(offer?.to_title ?? "another account")")
                case "dismissed":
                    add(.limit, .handled, "\(name) hit its \(hit.windowName); the switch was dismissed")
                case "offer":
                    add(.limit, .needsYou, "\(name) hit its \(hit.windowName); continue on \(offer?.to_title ?? "another account")?")
                default:
                    let resets = hit.resets_text.map { "; resets \($0)" } ?? ""
                    add(.limit, .needsYou, "\(name) hit its \(hit.windowName)\(resets)")
                }
            }
            // An approval or a question is the reason the agent waits; a second item would only repeat it.
            if approval == nil, questions == nil, let state = session.agentActivity?.state {
                let agent = session.agentActivity?.name?.label ?? "The agent"
                switch state {
                case .waitingForInput: add(.waiting, .needsYou, "\(agent) is waiting for your reply")
                case .needsAttention: add(.attention, .needsYou, "\(agent) needs attention")
                case .running: add(.running, .inProgress, "\(agent) is working")
                case .done:
                    if let began = session.since?[TerminalInboxKind.finished.hostKind],
                       now.timeIntervalSince1970 - began > finishedShownFor { break }
                    add(.finished, .handled, "\(agent) finished")
                case .idle: break
                }
            }
            if let change = session.account_switch, now.timeIntervalSince1970 - change.at < switchShownFor {
                add(.switched, .handled,
                    "Continued on \(change.to_title ?? "another account") after \(change.from_title ?? "the previous account") hit its limit",
                    since: change.at)
            }
        }
        for lost in source.recoverable where lost.interrupted_by_reboot == true {
            let began = lost.last_used_at ?? 0
            result.append(TerminalInboxItem(
                key: key(session: "recover:" + lost.id, kind: .error, since: began), host: source.host, session: nil,
                recovery: lost, kind: .error, tier: .needsYou, reason: "Interrupted by a restart and not restored",
                since: lost.last_used_at.map { Date(timeIntervalSince1970: $0) }, reachable: true, canMark: source.shared))
        }
        return result
    }

    /// Whether the limit's own reset time (when the host reports one) is behind us.
    static func limitHasReset(_ hit: TerminalLimitHit, now: Date) -> Bool {
        guard let resets = hit.resets_at else { return false }
        return resets <= now.timeIntervalSince1970
    }

    /// Needs-you items oldest first (an item with no start time last), the others newest first.
    static func sorted(_ items: [TerminalInboxItem]) -> [TerminalInboxItem] {
        items.sorted { a, b in
            if a.tier != b.tier { return a.tier.rawValue < b.tier.rawValue }
            switch (a.since, b.since) {
            case let (x?, y?): return a.tier == .needsYou ? x < y : x > y
            case (nil, _?): return false
            case (_?, nil): return true
            case (nil, nil): return a.id < b.id
            }
        }
    }
}

// MARK: Shared state on the host

struct TerminalRemoteInbox: Codable, Equatable {
    struct Entry: Codable, Equatable {
        /// "done" or "later".
        var state: String
        /// Epoch seconds a "later" item returns.
        var until: Int?
        var at: Int
        var by: String?
    }

    var revision = 0
    var items: [String: Entry] = [:]
    /// Whether this device may change the inbox. Only sent by the host.
    var may_edit: Bool?
}

enum TerminalInboxSaveResult {
    case saved(TerminalRemoteInbox)
    /// Another device changed the inbox first; this is what the host has now.
    case conflict(TerminalRemoteInbox)
}

struct TerminalInboxDraft: Decodable, Equatable {
    let draft: String
    let model: String
    /// The account folder the draft ran on, for the cost label.
    let account: String
    let agent: String
    /// False when a Codex session was drafted with Claude.
    let same_agent: Bool
}

extension TerminalHTTP {
    static func saveInbox(_ items: [String: TerminalRemoteInbox.Entry], baseRevision: Int,
                          on host: TerminalHost) async throws -> TerminalInboxSaveResult {
        struct Body: Encodable {
            let base_revision: Int
            let items: [String: TerminalRemoteInbox.Entry]
        }
        var request = try request(host.endpoint("inbox-state"), hostID: host.id)
        request.httpMethod = "PUT"
        request.httpBody = try JSONEncoder().encode(Body(base_revision: baseRevision, items: items))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await load(request, on: host)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: return .saved(try JSONDecoder().decode(TerminalRemoteInbox.self, from: data))
        case 409: return .conflict(try JSONDecoder().decode(TerminalRemoteInbox.self, from: data))
        default:
            if (400..<500).contains(status), let text = String(data: data, encoding: .utf8), !text.isEmpty, text.count < 300 {
                throw TerminalHostError.detail(text)
            }
            throw TerminalHostError.http(status)
        }
    }

    /// The last turns of the session, for drafting a reply in the app with the person's own API key.
    static func inboxContext(for session: TerminalSession, on host: TerminalHost) async throws -> TerminalInboxContext {
        guard var parts = URLComponents(url: host.endpoint("inbox-context"), resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.queryItems = [URLQueryItem(name: "socket", value: session.socket), URLQueryItem(name: "id", value: session.id),
                            URLQueryItem(name: "generation", value: session.generation)]
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        return try await fetch(try request(url, hostID: host.id), on: host)
    }

    /// Asks the host to draft a reply with the agent CLI, the fallback when there is no API key. It costs tokens on the
    /// session's own subscription.
    static func draftReply(for session: TerminalSession, on host: TerminalHost) async throws -> TerminalInboxDraft {
        var request = try request(host.endpoint("inbox-draft"), hostID: host.id)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.httpBody = try JSONEncoder().encode(["socket": session.socket, "id": session.id, "generation": session.generation])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await fetch(request, on: host)
    }
}

import CryptoKit
import Foundation
import Observation

/// One shown block of an agent conversation, as the host's `/v1/session-conversation` returns it.
struct ChatMessage: Codable, Identifiable, Hashable {
    let id: String
    /// `user`, `assistant`, `tool` or `notice`.
    let role: String
    /// `text`, `thinking`, `tool_call`, `tool_result` or `notice`.
    let kind: String
    let text: String
    let name: String?
    /// Links a `tool_call` to its `tool_result`.
    let call: String?
    let time: String?
    let truncated: Bool?
    /// A tool result the agent flagged as failed, or that reports a non-zero exit code. Older hosts omit it.
    let error: Bool?

    var isError: Bool { error == true }
    var isTruncated: Bool { truncated == true }

    /// `time` as a date: ISO 8601 (with or without fractional seconds) or epoch seconds or milliseconds.
    var date: Date? {
        guard let time = time?.trimmingCharacters(in: .whitespaces), !time.isEmpty else { return nil }
        if let epoch = Double(time) { return Date(timeIntervalSince1970: epoch > 1e11 ? epoch / 1000 : epoch) }
        return ChatTime.parse(time)
    }
}

enum ChatTime {
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()

    static func parse(_ text: String) -> Date? { fractional.date(from: text) ?? plain.date(from: text) }
}

/// A tool call the agent started and has no result for yet.
struct ChatLiveCall: Decodable, Hashable {
    let call: String
    let name: String
    let input: String
    let time: String?

    var date: Date? { time.flatMap(ChatTime.parse) }
}

/// What the agent is doing right now, as the host read it from the conversation file and the agent's screen.
struct ChatLive: Decodable, Equatable {
    /// The agent is part-way through a turn.
    let turn_open: Bool
    /// Tool calls without a result yet, oldest first.
    let calls: [ChatLiveCall]
    /// Seconds since the conversation file last changed.
    let age: Int
    /// The agent's own spinner word ("Pondering"), from its screen.
    let spinner: String?
    let compacting: Bool?
}

/// A message the reader sent from the chat that the conversation file does not show yet.
struct ChatPending: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let sentAt = Date()
    /// Messages that existed when it was sent: only a newer one can be its echo.
    let known: Set<String>
}

/// One page of the conversation. Offsets are byte positions in the host's file.
struct ChatPage: Decodable {
    let agent: String?
    let messages: [ChatMessage]
    let start: Int
    let end: Int
    /// Older messages exist before `start`.
    let more: Bool
    /// A scan stopped before the end of the host file. Older hosts omit this field.
    let more_after: Bool?
    /// Present when asked for (`live=1`) by a host that knows it.
    let live: ChatLive?
}

/// A message row: a tool call carries the result that answered it.
struct ChatRow: Identifiable, Hashable {
    let message: ChatMessage
    let result: ChatMessage?
    var id: String { message.id }

    /// Pairs each tool result with its call by `call` within `messages`. A result whose call is
    /// outside the window stays a row of its own.
    static func build(_ messages: [ChatMessage]) -> [ChatRow] {
        var calls = Set<String>()
        var results: [String: ChatMessage] = [:]
        for message in messages {
            guard let call = message.call else { continue }
            if message.kind == "tool_call" { calls.insert(call) }
            else if message.kind == "tool_result" { results[call] = message }
        }
        return messages.compactMap { message in
            if message.kind == "tool_result", let call = message.call, calls.contains(call) { return nil }
            if message.kind == "tool_call", let call = message.call {
                return ChatRow(message: message, result: results[call])
            }
            return ChatRow(message: message, result: nil)
        }
    }
}

/// The part of a conversation held in memory: contiguous pages, at most about `capacity` messages.
///
/// Older pages are added in front, newer ones behind. When older pages push the window over the
/// limit, the newest pages are dropped and `end` moves back, so the reader can reload forward with
/// `after=end`; when the reader returns towards the bottom and newer pages push it over, the oldest
/// pages are dropped instead.
struct ChatWindow {
    struct Slice: Equatable {
        var start: Int
        var end: Int
        var messages: [ChatMessage]
    }

    static let capacity = 300
    /// Polled pages are merged into the newest slice up to this size, so slices stay droppable.
    static let sliceLimit = 100

    private(set) var slices: [Slice] = []
    /// Older messages exist than the oldest slice holds.
    private(set) var hasOlder = false
    /// Newer messages exist than the newest slice holds (they were dropped to save memory).
    private(set) var hasNewer = false

    var messages: [ChatMessage] { slices.flatMap(\.messages) }
    var count: Int { slices.reduce(0) { $0 + $1.messages.count } }
    var start: Int? { slices.first?.start }
    var end: Int? { slices.last?.end }
    var isEmpty: Bool { slices.isEmpty }

    mutating func reset(with page: ChatPage) {
        slices = [Slice(start: page.start, end: page.end, messages: page.messages)]
        hasOlder = page.more
        hasNewer = false
    }

    /// Adds an older page in front. Returns true when newer pages were dropped to stay in bounds.
    @discardableResult
    mutating func addOlder(_ page: ChatPage) -> Bool {
        let known = Set(messages.map(\.id))
        let fresh = page.messages.filter { !known.contains($0.id) }
        slices.insert(Slice(start: page.start, end: slices.first?.start ?? page.end, messages: fresh), at: 0)
        hasOlder = page.more
        var dropped = false
        while count > Self.capacity, slices.count > 1 {
            slices.removeLast()
            hasNewer = true
            dropped = true
        }
        return dropped
    }

    /// Adds messages that follow the window. `caughtUp` says nothing newer is left on the host.
    mutating func addNewer(_ page: ChatPage, caughtUp: Bool) {
        guard !slices.isEmpty else { return }
        let known = Set(messages.map(\.id))
        let fresh = page.messages.filter { !known.contains($0.id) }
        let last = slices.count - 1
        if slices[last].messages.count + fresh.count <= Self.sliceLimit {
            slices[last].messages += fresh
            slices[last].end = max(slices[last].end, page.end)
        } else {
            slices.append(Slice(start: slices[last].end, end: max(slices[last].end, page.end), messages: fresh))
        }
        if caughtUp { hasNewer = false }
    }

    /// Drops the oldest pages while the window is over its limit. Returns true when anything went.
    @discardableResult
    mutating func trimOldest() -> Bool {
        var dropped = false
        while count > Self.capacity, slices.count > 1 {
            slices.removeFirst()
            hasOlder = true
            dropped = true
        }
        return dropped
    }
}

/// Loads and keeps up a conversation for the Chat view.
@MainActor
@Observable final class TerminalChat {
    enum Phase: Equatable {
        case loading
        case ready
        case notFound
        case failed(String)
    }

    static let notFoundText = "No conversation found for this session"
    static let pollInterval: Duration = .seconds(2)
    static let fastPollInterval: Duration = .milliseconds(500)
    /// How long the host may hold a request while the agent works, and while it is quiet. Seconds.
    static let workingWait = 6
    static let idleWait = 20

    private(set) var phase = Phase.loading
    private(set) var rows: [ChatRow] = []
    private(set) var agent: String?
    private(set) var hasOlder = false
    private(set) var hasNewer = false
    private(set) var loadingOlder = false
    private(set) var olderProblem: String?
    /// Counts the times new messages arrived after the newest one held, so the view can follow them.
    private(set) var arrivals = 0
    /// Messages that arrived while the reader was away from the bottom.
    private(set) var unseenCount = 0
    /// What the host last said the agent is doing.
    private(set) var live: ChatLive?
    /// Sent from the chat and not yet seen in the conversation.
    private(set) var pending: [ChatPending] = []
    /// Where the reader was when the view went away, so it comes back to the same place.
    var savedPosition: String?
    var savedAtBottom = true

    let sessionKey: [String]
    let hostID: UUID
    private var fastUntil = Date.distantPast
    /// The session reports the agent as working; the view keeps this current.
    var agentWorking = false

    /// The newest tool call without a result, when it is recent enough to still be running.
    var openCall: ChatRow? {
        guard let row = rows.last(where: { $0.message.kind == "tool_call" }), row.result == nil else { return nil }
        if let date = row.message.date { return Date().timeIntervalSince(date) < 600 ? row : nil }
        return rows.last?.id == row.id ? row : nil
    }

    private var window = ChatWindow()
    private var busy = false
    private var atBottom = true
    private let host: TerminalHost
    private let session: TerminalSession

    init(host: TerminalHost, session: TerminalSession) {
        self.host = host
        self.session = session
        sessionKey = session.stableIdentity
        hostID = host.id
        restoreSnapshot()
    }

    // MARK: Saved copy

    /// The newest part of the conversation as last seen, kept on disk so a chat opened after a
    /// relaunch shows at once and then catches up from where it was (GITKITTIE-202).
    private struct Snapshot: Codable {
        let agent: String?
        let start: Int
        let end: Int
        let hasOlder: Bool
        let messages: [ChatMessage]
        let savedAt: Date
    }

    private static let snapshotLifetime: TimeInterval = 7 * 24 * 3600
    private var savedEnd: Int?
    private var savedAt = Date.distantPast
    /// Shown from the saved copy and not yet caught up with the host.
    private var fromSnapshot = false

    private var snapshotURL: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let key = ([hostID.uuidString] + sessionKey).joined(separator: "\u{1f}")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return caches.appendingPathComponent("Chats", isDirectory: true).appendingPathComponent(name + ".json")
    }

    private func restoreSnapshot() {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              Date().timeIntervalSince(snapshot.savedAt) < Self.snapshotLifetime, !snapshot.messages.isEmpty else { return }
        window.reset(with: ChatPage(agent: snapshot.agent, messages: snapshot.messages, start: snapshot.start,
                                    end: snapshot.end, more: snapshot.hasOlder, more_after: nil, live: nil))
        agent = snapshot.agent
        phase = .ready
        savedEnd = snapshot.end
        fromSnapshot = true
        rows = ChatRow.build(window.messages)
        hasOlder = window.hasOlder
    }

    /// Writes the newest slice when it grew, at most every few seconds.
    private func saveSnapshot() {
        guard phase == .ready, !window.hasNewer, let slice = window.slices.last, slice.end != savedEnd,
              Date().timeIntervalSince(savedAt) > 3, let url = snapshotURL else { return }
        let snapshot = Snapshot(agent: agent, start: slice.start, end: slice.end,
                                hasOlder: window.slices.count > 1 || window.hasOlder,
                                messages: slice.messages, savedAt: Date())
        savedEnd = slice.end
        savedAt = Date()
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Shows a sent message at once and asks the host for news every half second for a while.
    func noteSent(_ text: String) {
        pending.append(ChatPending(text: text, known: Set(window.messages.map(\.id))))
        fastUntil = Date().addingTimeInterval(8)
    }

    /// Loads the newest page when nothing is loaded yet, then polls for new messages every two
    /// seconds until the surrounding task is cancelled (the view left the screen).
    func run() async {
        if window.isEmpty {
            await load()
        } else if fromSnapshot {
            // Catch up at once (no waiting request), so what happened since and the agent's state show quickly.
            fromSnapshot = false
            await forward()
        }
        while !Task.isCancelled {
            // The host holds the request until the file grows, so a new record shows at once. A host that
            // ignores `wait` answers at once, and then the old interval paces the loop.
            let began = Date()
            let held = await poll(wait: agentWorking ? Self.workingWait : Self.idleWait)
            if Task.isCancelled { break }
            if !held || Date().timeIntervalSince(began) < 1 {
                try? await Task.sleep(for: Date() < fastUntil ? Self.fastPollInterval
                                          : (agentWorking || openCall != nil ? .seconds(1) : Self.pollInterval))
            }
        }
    }

    func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        phase = .loading
        do {
            guard let page = try await Self.fetch(host: host, session: session, direction: .newest) else {
                phase = .notFound
                return
            }
            var initial = ChatWindow()
            initial.reset(with: page)
            olderProblem = nil
            if page.agent == "codex" {
                do { try await backfillCodexMessages(in: &initial) }
                catch {
                    guard !Task.isCancelled else { return }
                    olderProblem = error.localizedDescription
                }
            }
            guard !Task.isCancelled else { return }
            window = initial
            live = page.live
            agent = page.agent
            phase = .ready
            publish()
        } catch {
            if !Task.isCancelled { phase = .failed(error.localizedDescription) }
        }
    }

    private func backfillCodexMessages(in window: inout ChatWindow) async throws {
        // Codex can write dozens of tool records between two messages. Start with a few
        // earlier pages so the first view includes context even during a long tool run.
        for _ in 0..<2 {
            let messages = window.messages
            guard messages.lazy.filter({ $0.kind == "text" }).prefix(8).count < 8,
                  window.hasOlder, let start = window.start,
                  let page = try await Self.fetch(host: host, session: session, direction: .before(start)),
                  page.start < start, messages.count + page.messages.count <= ChatWindow.capacity else { return }
            window.addOlder(page)
        }
    }

    /// Replaces the window with the newest page, without the loading state, so what is shown stays
    /// until the new page is there.
    private func reloadNewest() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard let page = try? await Self.fetch(host: host, session: session, direction: .newest), !Task.isCancelled else { return }
        window.reset(with: page)
        live = page.live
        agent = page.agent
        phase = .ready
        arrivals += 1
        publish()
    }

    /// Loads the page before the oldest one. Returns false when the page could not be loaded or
    /// there is none, so the caller keeps the reading position as it is.
    @discardableResult
    func loadOlder() async -> Bool {
        guard !busy, phase == .ready, window.hasOlder, let start = window.start else { return false }
        busy = true
        loadingOlder = true
        olderProblem = nil
        defer { busy = false; loadingOlder = false }
        do {
            guard let page = try await Self.fetch(host: host, session: session, direction: .before(start)) else {
                olderProblem = Self.notFoundText
                return false
            }
            window.addOlder(page)
            publish()
            return true
        } catch {
            if !Task.isCancelled { olderProblem = error.localizedDescription }
            return false
        }
    }

    /// Reloads forward from the end of the window after newer pages were dropped.
    func loadNewer() async {
        guard !busy, phase == .ready, window.hasNewer else { return }
        await forward()
    }

    /// The reader reached the bottom of what is loaded, or left it.
    func setAtBottom(_ value: Bool) {
        atBottom = value
        if value { unseenCount = 0 }
        if value, window.trimOldest() { publish() }
    }

    /// One look for news. Returns true when the host held the request for news (it understands `wait`).
    @discardableResult
    private func poll(wait: Int) async -> Bool {
        guard !busy else { return false }
        if phase == .notFound {
            // The agent may not have written its file yet; look again without flashing a spinner.
            busy = true
            defer { busy = false }
            if let page = try? await Self.fetch(host: host, session: session, direction: .newest) {
                window.reset(with: page)
                agent = page.agent
                phase = .ready
                live = page.live
                publish()
            }
            return false
        }
        guard phase == .ready, !window.hasNewer, let end = window.end else { return false }
        // Waiting happens outside `busy`, so loading older messages or reloading is never blocked by it.
        let fetched: ChatPage?
        do {
            fetched = try await Self.fetch(host: host, session: session, direction: .after(end), wait: wait)
        } catch TerminalHostError.http(400) {
            // The transcript is not the one the window was read from (a new one after /clear, or a
            // stale saved copy): start again from its newest page.
            await reloadNewest()
            return false
        } catch {
            return false
        }
        guard let page = fetched, !Task.isCancelled, !busy, window.end == end else { return false }
        apply(page, from: end)
        let caughtUp = page.more_after.map { !$0 } ?? (page.messages.count < Self.pageLimit)
        if !caughtUp, page.end > end { await forward() }
        return true
    }

    private func apply(_ page: ChatPage, from: Int) {
        let caughtUp = page.more_after.map { !$0 } ?? (page.messages.count < Self.pageLimit)
        let known = Set(window.messages.map(\.id))
        let fresh = page.messages.filter { !known.contains($0.id) }
        let newest = window.messages.last?.id
        window.addNewer(page, caughtUp: caughtUp)
        if window.messages.last?.id != newest {
            arrivals += 1
            if !atBottom { unseenCount += fresh.filter { $0.kind == "text" || $0.kind == "tool_call" }.count }
        }
        if atBottom { window.trimOldest() }
        if let latest = page.live { live = latest }
        publish()
    }

    private func forward() async {
        guard !busy, let end = window.end else { return }
        busy = true
        defer { busy = false }
        var from = end
        // A page holds at most `limit` messages; keep reading until the host has nothing more.
        for _ in 0..<20 {
            do {
                guard let page = try await Self.fetch(host: host, session: session, direction: .after(from)) else { return }
                let caughtUp = page.more_after.map { !$0 } ?? (page.messages.count < Self.pageLimit)
                apply(page, from: from)
                if caughtUp || page.end <= from { return }
                from = page.end
            } catch {
                return
            }
        }
    }

    private func publish() {
        saveSnapshot()
        rows = ChatRow.build(window.messages)
        hasOlder = window.hasOlder
        hasNewer = window.hasNewer
        settlePending()
    }

    /// Drops each pending message once a newer user message with the same text has arrived.
    private func settlePending() {
        guard !pending.isEmpty else { return }
        let messages = window.messages
        pending.removeAll { item in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return messages.contains {
                $0.role == "user" && $0.kind == "text" && !item.known.contains($0.id)
                    && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == text
            }
        }
    }

    // MARK: Host requests

    static let pageLimit = 40

    enum Direction {
        case newest
        case before(Int)
        case after(Int)
    }

    /// Returns nil when the host has no conversation for the session (404).
    private static func fetch(host: TerminalHost, session: TerminalSession, direction: Direction,
                              wait: Int? = nil) async throws -> ChatPage? {
        guard var parts = URLComponents(url: host.endpoint("session-conversation"), resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        let limit: Int
        switch direction {
        case .after: limit = pageLimit
        case .newest, .before: limit = session.agentActivity?.name == .codex ? 100 : pageLimit
        }
        var items = [URLQueryItem(name: "socket", value: session.socket),
                     URLQueryItem(name: "id", value: session.id),
                     URLQueryItem(name: "generation", value: session.generation),
                     URLQueryItem(name: "limit", value: String(limit))]
        switch direction {
        case .newest:
            items.append(URLQueryItem(name: "live", value: "1"))
        case .before(let offset):
            items.append(URLQueryItem(name: "before", value: String(offset)))
        case .after(let offset):
            items.append(URLQueryItem(name: "after", value: String(offset)))
            items.append(URLQueryItem(name: "live", value: "1"))
            if let wait { items.append(URLQueryItem(name: "wait", value: String(wait))) }
        }
        parts.queryItems = items
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try TerminalHTTP.request(url, hostID: host.id)
        if let wait { request.timeoutInterval = TimeInterval(wait) + 15 }
        let client = TerminalHTTP.client(for: host)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await client.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateHasBadDate, .serverCertificateNotYetValid:
                throw TerminalHostError.untrustedCertificate
            default:
                throw error
            }
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return nil }
        guard status == 200 else { throw TerminalHostError.http(status) }
        return try JSONDecoder().decode(ChatPage.self, from: data)
    }
}

/// The transient row at the bottom of the chat: what the agent is doing right now.
struct ChatStatus: Equatable {
    let text: String
    /// When the step began, for the elapsed time. Nil when nobody knows.
    let since: Date?
    /// A spinner while the agent works; none while it waits for the reader.
    let spinning: Bool
    let systemImage: String

    /// Combines the host's live reading with the session's own state. Nil when the agent is not doing anything
    /// the reader is waiting on.
    ///
    /// - Parameters:
    ///   - live: the host's reading of the conversation file and the agent's screen, when the host sends one.
    ///   - state: the agent's reported state (hooks); nil when the agent does not report one.
    ///   - subagents: the subagents that are working, with what each is doing.
    ///   - approval: the headline of a pending permission request.
    ///   - waitingForTerminal: the agent asks something only the terminal can answer (a banner says so).
    ///   - lastActivity: the time of the newest message, used when nothing says when the step began.
    static func make(live: ChatLive?, state: TerminalAgentState?, subagents: [TerminalSubagent],
                     approval: String?, waitingForTerminal: Bool, lastActivity: Date?) -> ChatStatus? {
        if approval != nil {
            return ChatStatus(text: "Waiting for approval", since: nil, spinning: false, systemImage: "hand.raised.fill")
        }
        if waitingForTerminal { return nil }
        let quiet = state == .idle || state == .done
        // A file that stopped changing long ago says nothing about the present when no state backs it up.
        let open = live?.turn_open == true && !quiet && (state != nil || (live?.age ?? .max) < 600)
        let working = subagents.filter { $0.state == TerminalAgentState.running.rawValue }
        guard state == .running || open || !working.isEmpty else { return nil }
        let image = "ellipsis.bubble"
        if live?.compacting == true {
            return ChatStatus(text: "Compacting conversation…", since: lastActivity, spinning: true, systemImage: "arrow.down.right.and.arrow.up.left")
        }
        let calls = open ? (live?.calls ?? []) : []
        let extra = working.isEmpty ? "" : (working.count == 1 ? " · 1 subagent" : " · \(working.count) subagents")
        if let title = ChatToolSummary.liveTitle(calls) {
            return ChatStatus(text: title + extra, since: calls.compactMap(\.date).min() ?? lastActivity,
                              spinning: true, systemImage: "wrench.and.screwdriver")
        }
        if !working.isEmpty {
            let task = working.first?.task.map { ChatToolSummary.firstLine(of: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            let text = working.count == 1 ? "Subagent working" : "\(working.count) subagents working"
            let started = working.compactMap { $0.started.map { Date(timeIntervalSince1970: $0) } }.min()
            return ChatStatus(text: task.map { "\(text): \($0)" } ?? text + "…", since: started ?? lastActivity,
                              spinning: true, systemImage: "person.2")
        }
        let word = live?.spinner.flatMap { $0.isEmpty || $0 == "Working" ? nil : $0 } ?? "Thinking"
        return ChatStatus(text: word + "…", since: lastActivity, spinning: true, systemImage: image)
    }
}

/// Which sessions the reader switched to Chat, remembered while the app runs.
@MainActor
@Observable final class TerminalChatChoices {
    static let shared = TerminalChatChoices()
    private var chat: Set<[String]> = []

    func showsChat(_ session: TerminalSession) -> Bool { chat.contains(session.stableIdentity) }

    func set(_ showsChat: Bool, for session: TerminalSession) {
        if showsChat { chat.insert(session.stableIdentity) } else { chat.remove(session.stableIdentity) }
    }
}


/// One chat model per session, kept while the app runs so switching views loses nothing.
@MainActor
final class TerminalChatStore {
    static let shared = TerminalChatStore()
    private var chats: [[String]: TerminalChat] = [:]

    func chat(host: TerminalHost, session: TerminalSession) -> TerminalChat {
        let key = session.stableIdentity
        if let chat = chats[key], chat.hostID == host.id { return chat }
        let chat = TerminalChat(host: host, session: session)
        chats[key] = chat
        return chat
    }
}

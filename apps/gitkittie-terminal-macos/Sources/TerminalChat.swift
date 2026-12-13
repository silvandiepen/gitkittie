import Foundation
import Observation

/// One shown block of an agent conversation, as the host's `/v1/session-conversation` returns it.
struct ChatMessage: Decodable, Identifiable, Hashable {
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

    private(set) var phase = Phase.loading
    private(set) var rows: [ChatRow] = []
    private(set) var agent: String?
    private(set) var hasOlder = false
    private(set) var hasNewer = false
    private(set) var loadingOlder = false
    private(set) var olderProblem: String?
    /// Counts the times new messages arrived after the newest one held, so the view can follow them.
    private(set) var arrivals = 0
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
    }

    /// Shows a sent message at once and asks the host for news every half second for a while.
    func noteSent(_ text: String) {
        pending.append(ChatPending(text: text, known: Set(window.messages.map(\.id))))
        fastUntil = Date().addingTimeInterval(8)
    }

    /// Loads the newest page when nothing is loaded yet, then polls for new messages every two
    /// seconds until the surrounding task is cancelled (the view left the screen).
    func run() async {
        if window.isEmpty { await load() }
        while !Task.isCancelled {
            try? await Task.sleep(for: Date() < fastUntil ? Self.fastPollInterval
                                      : (agentWorking || openCall != nil ? .seconds(1) : Self.pollInterval))
            if Task.isCancelled { break }
            await poll()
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
        if value, window.trimOldest() { publish() }
    }

    private func poll() async {
        guard !busy else { return }
        if phase == .notFound {
            // The agent may not have written its file yet; look again without flashing a spinner.
            busy = true
            defer { busy = false }
            if let page = try? await Self.fetch(host: host, session: session, direction: .newest) {
                window.reset(with: page)
                agent = page.agent
                phase = .ready
                publish()
            }
            return
        }
        guard phase == .ready, !window.hasNewer else { return }
        await forward()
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
                let newest = window.messages.last?.id
                window.addNewer(page, caughtUp: caughtUp)
                if window.messages.last?.id != newest { arrivals += 1 }
                if atBottom { window.trimOldest() }
                publish()
                if caughtUp || page.end <= from { return }
                from = page.end
            } catch {
                return
            }
        }
    }

    private func publish() {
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
    private static func fetch(host: TerminalHost, session: TerminalSession, direction: Direction) async throws -> ChatPage? {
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
        case .newest: break
        case .before(let offset): items.append(URLQueryItem(name: "before", value: String(offset)))
        case .after(let offset): items.append(URLQueryItem(name: "after", value: String(offset)))
        }
        parts.queryItems = items
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        let request = try TerminalHTTP.request(url, hostID: host.id)
        let client = TerminalHTTP.client(for: host)
        defer { if host.certificateSHA256 != nil { client.finishTasksAndInvalidate() } }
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

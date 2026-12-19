import SwiftUI

/// One limit window of an agent account, as a host reports it: a percentage, when it resets and how long it is.
struct TerminalUsageWindow: Codable, Hashable, Identifiable {
    let id: String
    let label: String
    let used_percent: Double
    let resets_at: TimeInterval?
    let window_minutes: Int?
    /// True when the window ended after the host last saw it: `used_percent` is then 0 and `resets_at` is when it ended.
    var reset: Bool?
    var as_of: TimeInterval?
    var used_usd: Double?
    var limit_usd: Double?
    var period: String?
    /// "five_hour" or "weekly" for an agent's two main limits, so the same limit sits in the same place for every account.
    var slot: String?

    var hasEnded: Bool { reset == true }

    /// How much of the window is left, 0...100.
    var remaining: Double { max(0, min(100, 100 - used_percent)) }

    /// Readings older than this are shown as "Last reported …".
    static let staleAfter: TimeInterval = 30 * 60

    /// The age of the reading when it is old enough to say so, nil when it is fresh or unknown.
    func staleAge(now: Date) -> TimeInterval? {
        guard !hasEnded, let as_of else { return nil }
        let age = now.timeIntervalSince1970 - as_of
        return age > Self.staleAfter ? age : nil
    }

    /// The limit is used up (or within 2% of it).
    var isExhausted: Bool { !hasEnded && remaining <= 2 }
    /// Nearly used up: 20% or less is left.
    var isLow: Bool { !hasEnded && remaining <= 20 }
}

/// When a window is expected to run out at the recent pace, estimated on the host from timestamped readings.
struct TerminalUsageForecast: Codable, Hashable {
    let window: String
    let label: String
    let exhausts_at: TimeInterval
}

struct TerminalUsageRecommendation: Codable, Hashable {
    let reason: String
}

struct TerminalUsageCredits: Codable, Hashable {
    let unlimited: Bool
    let balance: String?
}

/// One Claude or Codex account on a host: numbers, labels, the plan, and the address the account is signed in as
/// (so a folder signed in to the wrong login is visible). Never a token or an account identifier.
struct TerminalUsageAccount: Codable, Hashable, Identifiable {
    let agent: String
    let account: String
    let title: String
    let plan: String?
    /// ok, no_data, not_set_up, signed_out or unavailable.
    let state: String
    /// What fixes a missing state: set_up, start_session or sign_in.
    let action: String?
    let message: String?
    let windows: [TerminalUsageWindow]
    let as_of: TimeInterval?
    var resets_available: Int?
    var limit_reached: Bool?
    var credits: TerminalUsageCredits?
    /// The address this account folder is signed in as. Older hosts send none.
    var email: String?
    /// The title of another shown account of this agent signed in as the same person, when there is one.
    var same_login_as: String?
    /// Accounts that share one quota carry the same label. Older hosts send none.
    var quota_group: String?
    var forecast: TerminalUsageForecast?
    /// Set on the one account of this agent to start the next session on, when the host can tell.
    var use_next: TerminalUsageRecommendation?
    /// What this account does when its agent runs out of limit, when a fallback is set.
    var fallback: TerminalAccountFallback?

    var id: String { "\(agent)/\(account)" }

    /// The warning for an account that shares its login with another, with how to fix it.
    var sameLoginWarning: String? {
        same_login_as.map { "Same login as \($0) — sign in with the right account" }
    }

    /// The title without its agent name: "Personal" for "Claude Personal".
    var shortTitle: String {
        let prefix = agent.capitalized
        guard title.hasPrefix(prefix + " ") else { return title }
        return String(title.dropFirst(prefix.count + 1))
    }

    /// For a Claude account: the label of the 5-hour or Weekly window it has not reported, when it reports the other.
    var missingClaudeWindow: String? {
        let have = Set(windows.map(\.id))
        guard !have.isEmpty, have.isDisjoint(with: ["five_hour", "seven_day"]) == false else { return nil }
        if !have.contains("five_hour") { return "5-hour" }
        if !have.contains("seven_day") { return "Weekly" }
        return nil
    }

    /// The window that is closest to its limit, ignoring windows that have already reset.
    var worstWindow: TerminalUsageWindow? {
        windows.filter { !$0.hasEnded }.max { $0.used_percent < $1.used_percent }
    }

    /// The 5-hour or Weekly limit, whichever the host reports in that slot.
    func window(slot: String) -> TerminalUsageWindow? {
        windows.first { $0.slot == slot }
            ?? windows.first { slot == "five_hour" ? $0.id == "five_hour" : $0.id == "seven_day" }
            // A host from before slots: Codex's primary and secondary windows, told apart by their length.
            ?? windows.first { $0.slot == nil && $0.id.contains(":") == false && $0.window_minutes == (slot == "five_hour" ? 300 : 10080) }
    }

    /// Windows beyond the two main limits (spend limits, other Codex buckets).
    var extraWindows: [TerminalUsageWindow] {
        windows.filter { $0.slot == nil && $0.id != "five_hour" && $0.id != "seven_day" }
    }

    /// When a blocked or nearly used up account is usable again: the latest reset among the limits that are used up.
    func nextUsefulReset(now: Date) -> (window: TerminalUsageWindow, date: Date)? {
        let low = windows.filter { $0.isLow && $0.resets_at != nil }
        let blocked = low.filter(\.isExhausted)
        // Blocked: usable again once every used-up limit has reset. Only nearly used up: when the tightest one resets.
        let relevant = blocked.isEmpty ? low.min { $0.remaining < $1.remaining }.map { [$0] } ?? [] : blocked
        return relevant
            .compactMap { window in window.resets_at.map { (window, Date(timeIntervalSince1970: $0)) } }
            .filter { $0.1 > now }
            .max { $0.1 < $1.1 }
    }
}

/// Accounts the person chose to hide from Usage, per host. Kept in AppStorage as a JSON list of keys.
struct TerminalUsageHidden: RawRepresentable, Equatable {
    static let storageKey = "terminal.usage.hidden"
    private(set) var keys: Set<String>

    init(keys: Set<String> = []) { self.keys = keys }

    init?(rawValue: String) {
        guard let data = rawValue.data(using: .utf8), let list = try? JSONDecoder().decode([String].self, from: data) else {
            return nil
        }
        keys = Set(list)
    }

    var rawValue: String {
        (try? JSONEncoder().encode(keys.sorted())).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    static func key(_ account: TerminalUsageAccount, on host: UUID) -> String { "\(host.uuidString)/\(account.id)" }

    func contains(_ account: TerminalUsageAccount, on host: UUID) -> Bool {
        keys.contains(Self.key(account, on: host))
    }

    mutating func hide(_ account: TerminalUsageAccount, on host: UUID) { keys.insert(Self.key(account, on: host)) }
    mutating func show(_ account: TerminalUsageAccount, on host: UUID) { keys.remove(Self.key(account, on: host)) }

    mutating func showAll(on host: UUID) { keys = keys.filter { !$0.hasPrefix(host.uuidString + "/") } }

    /// Accounts of `host` that are not hidden.
    func visible(_ accounts: [TerminalUsageAccount], on host: UUID) -> [TerminalUsageAccount] {
        accounts.filter { !contains($0, on: host) }
    }
}

private struct TerminalUsageReply: Decodable {
    let accounts: [TerminalUsageAccount]
}

extension TerminalHTTP {
    /// `hidden` are the accounts ("claude/.claude-work") this device hides, so the host never recommends one of them.
    static func agentUsage(on host: TerminalHost, hidden: [String] = []) async throws -> [TerminalUsageAccount] {
        var endpoint = host.endpoint("agent-usage")
        if !hidden.isEmpty, var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) {
            components.queryItems = [URLQueryItem(name: "hidden", value: hidden.joined(separator: ","))]
            endpoint = components.url ?? endpoint
        }
        var request = try request(endpoint, hostID: host.id)
        request.timeoutInterval = 40
        let reply: TerminalUsageReply = try await fetch(request, on: host)
        return reply.accounts
    }
}

/// The usage of every connected host's agent accounts, refreshed about once a minute.
@MainActor @Observable final class TerminalUsageModel {
    var reports: [UUID: [TerminalUsageAccount]] = [:]
    /// Why a host's usage is unavailable, such as a host that predates the usage panel.
    var problems: [UUID: String] = [:]
    var refreshing = false
    /// True once a first refresh has finished, so "loading" and "nothing here" are told apart.
    var hasLoaded = false
    /// When each host last answered.
    var updated: [UUID: Date] = [:]

    /// The accounts of `host` the device hides, read from the same setting the panel and gauges use.
    private static func hiddenIDs(on host: UUID) -> [String] {
        let stored = UserDefaults.standard.string(forKey: TerminalUsageHidden.storageKey) ?? ""
        let keys = TerminalUsageHidden(rawValue: stored)?.keys ?? []
        let prefix = host.uuidString + "/"
        return keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.sorted()
    }

    func refresh(_ hosts: [TerminalHost]) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false; hasLoaded = true }
        let hidden = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, Self.hiddenIDs(on: $0.id)) })
        await withTaskGroup(of: (UUID, [TerminalUsageAccount]?, String?).self) { tasks in
            for host in hosts {
                let hiddenHere = hidden[host.id] ?? []
                tasks.addTask {
                    do { return (host.id, try await TerminalHTTP.agentUsage(on: host, hidden: hiddenHere), nil) }
                    catch TerminalHostError.http(404) {
                        return (host.id, nil, "This host does not report usage yet. \(TerminalHostVersion.olderHostHint)")
                    }
                    catch { return (host.id, nil, error.localizedDescription) }
                }
            }
            for await (id, accounts, problem) in tasks {
                reports[id] = accounts ?? reports[id]
                problems[id] = problem
                if accounts != nil { updated[id] = Date() }
            }
        }
        let known = Set(hosts.map(\.id))
        reports = reports.filter { known.contains($0.key) }
        problems = problems.filter { known.contains($0.key) }
        updated = updated.filter { known.contains($0.key) }
    }

    /// "Claude Work 62% · Personal 18% · Codex 40%": the worst window of each account.
    func summary(hosts: [TerminalHost], hidden: TerminalUsageHidden = TerminalUsageHidden()) -> String? {
        let reporting = hosts.filter { !hidden.visible(reports[$0.id] ?? [], on: $0.id).isEmpty }
        var parts: [String] = []
        for host in reporting {
            var seen = Set<String>()
            for account in hidden.visible(reports[host.id] ?? [], on: host.id) {
                let name = seen.insert(account.agent).inserted ? account.title : account.shortTitle
                let value = account.worstWindow.map { "\(Int($0.used_percent.rounded()))%" } ?? "–"
                parts.append("\(reporting.count > 1 ? "\(host.name) " : "")\(name) \(value)")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension TerminalUsageAccount {
    var stateText: String? {
        switch state {
        case "signed_out": "Signed out"
        case "not_set_up": "Not set up"
        case "no_data":
            agent == "claude" ? "Waiting for Claude's next reply" : "No limits reported"
        case "unavailable": message ?? "Limits could not be read"
        default: nil
        }
    }

    var actionText: String? {
        switch action {
        case "set_up": "Turn on Usage Limits in Agent Setup. Claude Code then reports them while a session runs."
        case "start_session": "Claude Code reports its limits with each reply, for Pro, Max and Ultra plans. They appear after the next reply on this account."
        case "sign_in": agent == "claude" ? "Sign in with Add → Sign In to a Tool." : "Sign in with Add → Sign In to a Tool, then check again."
        default: nil
        }
    }
}

enum TerminalUsageFormat {
    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    static func clock(_ date: Date, now: Date) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        if minutes >= 1440 { return "\(minutes / 1440)d \((minutes % 1440) / 60)h" }
        if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes)m"
    }

    /// "Resets in 2h 14m (14:30)", or "Reset at 14:30 · awaiting new reading" once it has passed.
    static func reset(_ window: TerminalUsageWindow, now: Date) -> String? {
        guard let resets = window.resets_at else { return nil }
        let date = Date(timeIntervalSince1970: resets)
        if window.hasEnded || date <= now {
            return "Reset at \(clock(date, now: now)) · awaiting new reading"
        }
        return "Resets in \(duration(date.timeIntervalSince(now))) (\(clock(date, now: now)))"
    }

    /// "Last reported 42 min ago", with longer ages in hours.
    static func lastReported(age: TimeInterval) -> String {
        let minutes = max(1, Int((age / 60).rounded()))
        return minutes < 60 ? "Last reported \(minutes) min ago" : "Last reported \(duration(age)) ago"
    }

    /// "~45 min", "~1h 20m": a coarse span for a forecast.
    static func approximately(_ seconds: TimeInterval) -> String {
        let minutes = max(5, Int((seconds / 60 / 5).rounded()) * 5)
        return minutes < 60 ? "~\(minutes) min" : "~\(duration(TimeInterval(minutes * 60)))"
    }

    static func asOf(_ stamp: TimeInterval, now: Date) -> String {
        let date = Date(timeIntervalSince1970: stamp)
        let age = now.timeIntervalSince(date)
        if age < 90 { return "as of now" }
        return "as of \(clock(date, now: now)) (\(duration(age)) ago)"
    }
}

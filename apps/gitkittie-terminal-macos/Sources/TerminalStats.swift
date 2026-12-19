import SwiftUI

/// One day of one agent account and model on a host: tokens by kind and the estimated API-equivalent cost.
/// The host sends no e-mail address, only the account folder's title and plan.
struct TerminalStatsDay: Codable, Hashable {
    let date: String
    let agent: String
    let account: String
    let account_title: String
    let plan: String?
    let model: String
    let input: Int
    let output: Int
    let cache_read: Int
    let cache_write: Int
    let requests: Int
    let total_tokens: Int
    /// Nil for a model without a known price: its tokens are counted, its cost is not guessed.
    let cost: Double?
}

/// One agent conversation, live or ended, with its numbers for the range asked for.
struct TerminalStatsSession: Codable, Hashable {
    let id: String
    let agent: String
    let account: String
    let account_title: String
    let plan: String?
    let models: [String]
    let project: String?
    let project_path: String?
    let first_at: TimeInterval
    let last_at: TimeInterval
    let input: Int
    let output: Int
    let cache_read: Int
    let cache_write: Int
    let requests: Int
    let total_tokens: Int
    let cost: Double?
    let unpriced_tokens: Int
    let live: Bool
    let name: String?
    let tmux_session: String?
    let subagent_tokens: Int
    let subagent_requests: Int
    let subagent_cost: Double?
}

struct TerminalStatsReport: Codable {
    let device: String?
    let generated_at: TimeInterval
    let complete: Bool?
    let days: [TerminalStatsDay]
    let sessions: [TerminalStatsSession]
    let prices_version: String?
}

extension TerminalHTTP {
    static func agentStats(on host: TerminalHost, days: Int) async throws -> TerminalStatsReport {
        guard var parts = URLComponents(url: host.endpoint("agent-stats"), resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.queryItems = [URLQueryItem(name: "days", value: String(days))]
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        // The first read of months of transcripts is spread over several requests; each is capped on the host.
        request.timeoutInterval = 40
        return try await fetch(request, on: host)
    }
}

/// A day row tagged with the host it came from, so the same numbers can be grouped by device.
struct TerminalStatsRow: Identifiable, Hashable {
    let id: Int
    let device: String
    let day: TerminalStatsDay

    var date: Date { TerminalStatsFormat.day(day.date) }
}

struct TerminalStatsSessionRow: Identifiable, Hashable {
    let id: String
    let device: String
    let session: TerminalStatsSession
}

enum TerminalStatsGrouping: String, CaseIterable, Identifiable {
    case model = "Model", subscription = "Subscription", device = "Device", agent = "Agent"
    var id: String { rawValue }
}

enum TerminalStatsMetric: String, CaseIterable, Identifiable {
    case tokens = "Tokens", cost = "Cost"
    var id: String { rawValue }
}

/// A total over a set of rows: tokens always, cost only from the rows that have a price.
struct TerminalStatsTotal: Hashable {
    var tokens = 0
    var cost = 0.0
    var unpricedTokens = 0
    var requests = 0

    mutating func add(_ day: TerminalStatsDay) {
        tokens += day.total_tokens
        requests += day.requests
        if let value = day.cost { cost += value } else { unpricedTokens += day.total_tokens }
    }

    func value(_ metric: TerminalStatsMetric) -> Double { metric == .tokens ? Double(tokens) : cost }
}

struct TerminalStatsSlice: Identifiable, Hashable {
    let name: String
    let total: TerminalStatsTotal
    var id: String { name }
}

extension TerminalStatsRow {
    func label(_ grouping: TerminalStatsGrouping) -> String {
        switch grouping {
        case .model: day.model
        case .subscription: day.plan.map { "\(day.account_title) · \($0)" } ?? day.account_title
        case .device: device
        case .agent: day.agent == "claude" ? "Claude" : day.agent == "codex" ? "Codex" : day.agent.capitalized
        }
    }
}

enum TerminalStatsFormat {
    private static let parser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.calendar = Calendar.current
        formatter.timeZone = .current
        return formatter
    }()

    static func day(_ text: String) -> Date { parser.date(from: text) ?? .distantPast }

    /// "1.2M", "34k", "980".
    static func tokens(_ count: Int) -> String {
        switch count {
        case 1_000_000_000...: String(format: "%.1fB", Double(count) / 1_000_000_000)
        case 1_000_000...: String(format: "%.1fM", Double(count) / 1_000_000)
        case 10_000...: "\(count / 1000)k"
        case 1000...: String(format: "%.1fk", Double(count) / 1000)
        default: "\(count)"
        }
    }

    static func cost(_ value: Double) -> String {
        value >= 100 ? String(format: "$%.0f", value) : String(format: "$%.2f", value)
    }

    static func model(_ id: String) -> String {
        // "claude-opus-5-5-20261001" reads as "opus 5.5"; ids that are not Claude's stay as they are.
        guard id.hasPrefix("claude-") else { return id }
        var parts = id.dropFirst("claude-".count).split(separator: "-").map(String.init)
        if let last = parts.last, last.count >= 6, last.allSatisfy(\.isNumber) { parts.removeLast() }
        guard let family = parts.first else { return id }
        let version = parts.dropFirst().joined(separator: ".")
        return version.isEmpty ? family : "\(family) \(version)"
    }
}

/// The stats of every connected host, merged. A host that cannot be reached is named and left out; the rest still show.
@MainActor @Observable final class TerminalStatsModel {
    var rows: [TerminalStatsRow] = []
    var sessions: [TerminalStatsSessionRow] = []
    /// Why a host's numbers are missing, by host name.
    var problems: [UUID: String] = [:]
    var hostNames: [UUID: String] = [:]
    var loading = false
    var hasLoaded = false
    /// True while a host is still reading its transcripts for the first time.
    var reading = false
    var pricesVersion: String?
    private var replies: [UUID: TerminalStatsReport] = [:]
    private var generation = 0

    func refresh(_ hosts: [TerminalHost], days: Int) async {
        generation += 1
        let mine = generation
        loading = true
        defer { if mine == generation { loading = false; hasLoaded = true } }
        hostNames = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.name) })
        var pending = hosts
        var attempts = 0
        // A host that is still reading its history answers with what is ready: ask again until it is complete.
        while !pending.isEmpty, attempts < 40 {
            await fetch(pending, days: days, generation: mine)
            guard mine == generation else { return }
            pending = pending.filter { replies[$0.id]?.complete == false && problems[$0.id] == nil }
            reading = !pending.isEmpty
            attempts += 1
            if !pending.isEmpty { try? await Task.sleep(for: .seconds(1)) }
            if Task.isCancelled { break }
        }
        if mine == generation { reading = false }
    }

    private func fetch(_ hosts: [TerminalHost], days: Int, generation mine: Int) async {
        await withTaskGroup(of: (UUID, TerminalStatsReport?, String?).self) { tasks in
            for host in hosts {
                tasks.addTask {
                    do { return (host.id, try await TerminalHTTP.agentStats(on: host, days: days), nil) }
                    catch TerminalHostError.http(404) {
                        return (host.id, nil, "This host does not report stats yet. \(TerminalHostVersion.olderHostHint)")
                    }
                    catch { return (host.id, nil, error.localizedDescription) }
                }
            }
            for await (id, report, problem) in tasks where mine == generation {
                if let report { replies[id] = report }
                problems[id] = problem
            }
        }
        guard mine == generation else { return }
        let known = Set(hostNames.keys)
        replies = replies.filter { known.contains($0.key) }
        problems = problems.filter { known.contains($0.key) }
        merge()
    }

    private func merge() {
        var rows: [TerminalStatsRow] = []
        var sessions: [TerminalStatsSessionRow] = []
        for (host, report) in replies.sorted(by: { (hostNames[$0.key] ?? "") < (hostNames[$1.key] ?? "") }) {
            let device = hostNames[host] ?? report.device ?? "Host"
            for day in report.days { rows.append(TerminalStatsRow(id: rows.count, device: device, day: day)) }
            for session in report.sessions {
                sessions.append(TerminalStatsSessionRow(id: "\(host.uuidString)/\(session.agent)/\(session.id)",
                                                        device: device, session: session))
            }
        }
        self.rows = rows
        self.sessions = sessions
        pricesVersion = replies.values.compactMap(\.prices_version).first
    }

    /// The hosts that did not answer, as "couldn't reach X" notes.
    var notes: [(id: UUID, text: String)] {
        problems.sorted { (hostNames[$0.key] ?? "") < (hostNames[$1.key] ?? "") }
            .map { ($0.key, "Couldn't reach \(hostNames[$0.key] ?? "a host"): \($0.value)") }
    }
}

extension Collection where Element == TerminalStatsRow {
    var total: TerminalStatsTotal {
        var total = TerminalStatsTotal()
        for row in self { total.add(row.day) }
        return total
    }

    func slices(by grouping: TerminalStatsGrouping) -> [TerminalStatsSlice] {
        var sums: [String: TerminalStatsTotal] = [:]
        for row in self { sums[row.label(grouping), default: TerminalStatsTotal()].add(row.day) }
        return sums.map { TerminalStatsSlice(name: $0.key, total: $0.value) }
            .sorted { ($0.total.cost, Double($0.total.tokens)) > ($1.total.cost, Double($1.total.tokens)) }
    }
}

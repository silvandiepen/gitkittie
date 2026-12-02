import Foundation
import GitKittieKit
import GitPontCore
import OSLog

enum ProviderFeature: String, Sendable {
    case appRefresh, agentAccess, outbox, reviewInbox
}

enum ProviderAccess {
    @TaskLocal static var feature: ProviderFeature = .appRefresh
    @TaskLocal static var agent: AgentProviderCall?
    @TaskLocal static var fresh = false
    @TaskLocal static var resource: ProviderResource?
}

struct ProviderResource: Hashable, Sendable {
    enum Kind: Hashable, Sendable { case listing, tree, text, laneTexts }
    let repository: GitRepositoryReference
    let branch: String
    let path: String
    let kind: Kind

    static func parent(_ path: String) -> String {
        path.split(separator: "/").dropLast().joined(separator: "/")
    }

    func isAffected(by changed: ProviderResource) -> Bool {
        guard repository == changed.repository, branch == changed.branch else { return false }
        switch kind {
        case .text: return path == changed.path
        case .laneTexts: return path == Self.parent(changed.path)
        case .listing, .tree: return path.isEmpty || changed.path.hasPrefix(path + "/")
        }
    }

    /// The directory listing whose validator also covers the file bodies.
    func covers(_ content: ProviderResource) -> Bool {
        guard repository == content.repository, branch == content.branch else { return false }
        switch (kind, content.kind) {
        case (.tree, .text), (.tree, .laneTexts):
            return path.isEmpty || content.path == path || content.path.hasPrefix(path + "/")
        case (.listing, .laneTexts):
            return path == content.path
        case (.listing, .text):
            let parent = Self.parent(content.path)
            return path == parent || (content.path.hasSuffix("/review.md") && path == Self.parent(parent))
        default:
            return false
        }
    }
}

struct AgentBudgetError: LocalizedError {
    var errorDescription: String? { "Agent provider budget exceeded. Slow down and retry in a minute." }
}

actor AgentProviderBudget {
    private let limit: Int
    private let now: @Sendable () -> TimeInterval
    private var windows: [String: [TimeInterval]] = [:]

    init(limit: Int = 30, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.limit = limit
        self.now = now
    }

    func admit(_ client: String) -> Bool {
        let time = now()
        windows = windows.compactMapValues { times in
            let recent = times.filter { time - $0 < 60 }
            return recent.isEmpty ? nil : recent
        }
        guard windows[client, default: []].count < limit else { return false }
        windows[client, default: []].append(time)
        return true
    }
}

/// A tool is charged once, when it first reaches the network. Keep a single admission
/// for all of its requests so a multipart write can finish after it has started.
actor AgentProviderCall {
    let client: String
    let budget: AgentProviderBudget
    private var admission: Task<Bool, Never>?

    init(client: String, budget: AgentProviderBudget) {
        self.client = client
        self.budget = budget
    }

    func admit() async throws {
        if admission == nil {
            admission = Task { [budget, client] in await budget.admit(client) }
        }
        try await check()
    }

    func check() async throws {
        if let admission, await !admission.value { throw AgentBudgetError() }
    }
}

actor ProviderCallCounter {
    private(set) var totals: [ProviderFeature: Int] = [:]

    func record(_ feature: ProviderFeature) {
        totals[feature, default: 0] += 1
        #if DEBUG
        let total = totals[feature, default: 0]
        Logger(subsystem: "app.hakobs.gitkanban", category: "ProviderCalls")
            .debug("\(feature.rawValue, privacy: .public) provider requests: \(total)")
        #endif
    }
}

private struct CountedProviderEdge: HTTPClient {
    let base: any HTTPClient
    let counter: ProviderCallCounter

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await ProviderAccess.agent?.admit()
        await counter.record(ProviderAccess.feature)
        return try await base.send(request)
    }
}

/// Shared by the app and agent tools for one signed-in provider connection.
actor ProviderHTTPClient: HTTPClient {
    private struct Key: Hashable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data?
        let resource: ProviderResource
    }

    private struct Entry {
        let response: HTTPResponse
        let validatedAt: TimeInterval
        let listingVersion: String?
    }

    private struct Pending {
        let id: UUID
        let agent: AgentProviderCall?
        let task: Task<HTTPResponse, Error>
    }

    private let edge: CountedProviderEdge
    private let now: @Sendable () -> TimeInterval
    private var cache: [Key: Entry] = [:]
    private var pending: [Key: Pending] = [:]
    private var cachedBytes = 0

    init(base: any HTTPClient = ConditionalRequestCache.shared, counter: ProviderCallCounter,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.edge = CountedProviderEdge(base: base, counter: counter)
        self.now = now
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let resource = ProviderAccess.resource
        let fresh = ProviderAccess.fresh
        guard fresh || (resource != nil && (request.method == "GET" || resource?.kind == .laneTexts)) else {
            return try await edge.send(request)
        }

        // GitPont has already added a validator, keyed by URL. Use the validator
        // for this exact representation and keep its body for later cache hits.
        // Write preparation always asks for the latest complete response.
        var outgoing = request
        outgoing.headers = request.headers.filter { $0.key.caseInsensitiveCompare("If-None-Match") != .orderedSame }
        guard !fresh, let resource else { return try await edge.send(outgoing) }

        let key = Key(method: outgoing.method, url: outgoing.url, headers: outgoing.headers,
                      body: outgoing.body, resource: resource)
        let time = now()
        let version = listingVersion(for: key)
        // UI refreshes always revalidate their listings. Coalesce duplicate README
        // lookups in the same refresh. Agent reads share a 45-second freshness window.
        let freshness: TimeInterval = ProviderAccess.feature == .agentAccess ? 45 : (resource.kind == .text ? 2 : 0)
        let previous = cache[key]
        if let previous {
            let matchesListing = version != nil && previous.listingVersion == version && previous.response.statusCode != 404
            let recentlyRead = version == nil && time - previous.validatedAt < freshness
            if matchesListing || recentlyRead { return previous.response }
        }
        if let running = pending[key] {
            do {
                return try await running.task.value
            } catch is AgentBudgetError where running.agent !== ProviderAccess.agent {
                // The other client was refused before reaching the provider. This
                // caller must get its own admission decision.
                if pending[key]?.id == running.id { pending[key] = nil }
                return try await send(request)
            }
        }

        if outgoing.method == "GET", let etag = previous?.response.header("ETag") {
            outgoing.headers["If-None-Match"] = etag
        }
        let id = UUID()
        let task = Task { [edge, outgoing] in
            let response = try await edge.send(outgoing)
            if response.statusCode == 304, let previous { return previous.response }
            return response
        }
        pending[key] = Pending(id: id, agent: ProviderAccess.agent, task: task)
        defer { if pending[key]?.id == id { pending[key] = nil } }
        let response = try await task.value
        // A write may have invalidated this request while it was in flight.
        if pending[key]?.id == id {
            if (200..<300).contains(response.statusCode) || response.statusCode == 404 {
                remember(Entry(response: response, validatedAt: now(), listingVersion: version), for: key)
            } else {
                forget(key)
            }
        }
        return response
    }

    private func remember(_ entry: Entry, for key: Key) {
        forget(key)
        let capacity = 24 * 1_024 * 1_024
        guard entry.response.body.count <= capacity else { return }
        cache[key] = entry
        cachedBytes += entry.response.body.count
        while cache.count > 1_024 || cachedBytes > capacity {
            guard let oldest = cache.min(by: { $0.value.validatedAt < $1.value.validatedAt }) else { break }
            forget(oldest.key)
        }
    }

    private func forget(_ key: Key) {
        if let entry = cache.removeValue(forKey: key) { cachedBytes -= entry.response.body.count }
    }

    private func listingVersion(for key: Key) -> String? {
        guard key.resource.kind == .text || key.resource.kind == .laneTexts,
              let start = BoardReadPass.startedAt else { return nil }
        let listings = cache.filter { listing, entry in
            listing.resource.covers(key.resource) && entry.validatedAt >= start
        }
        guard let nearest = listings.keys.max(by: { $0.resource.path.count < $1.resource.path.count }) else { return nil }
        let pages = listings.filter { $0.key.resource == nearest.resource }
        // A multi-page result needs a validator over every page. Fall back to
        // conditional file reads when GitPont returns separate HTTP pages.
        guard pages.count == 1, let entry = pages[nearest],
              (200..<300).contains(entry.response.statusCode),
              entry.response.header("X-Next-Page").map({ $0.isEmpty }) ?? true,
              entry.response.header("Link")?.contains("rel=\"next\"") != true,
              let etag = entry.response.header("ETag") else { return nil }
        return "\(nearest.url.absoluteString)|\(etag)"
    }

    func discard(_ resource: ProviderResource) {
        for key in cache.keys.filter({ $0.resource == resource }) { forget(key) }
    }

    func invalidate(_ paths: [ProviderResource]) {
        let affected = cache.keys.filter { key in paths.contains { key.resource.isAffected(by: $0) } }
        for key in affected { forget(key) }
        pending = pending.filter { key, _ in !paths.contains { key.resource.isAffected(by: $0) } }
    }
}

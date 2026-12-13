#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GitKittieKit
import GitPontCore
#if canImport(OSLog)
import OSLog
#endif

enum ProviderFeature: String, Sendable {
    case appRefresh, agentAccess, outbox, reviewInbox, updates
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

/// Which account a request is charged to: the host and a digest of its credential, so
/// two sign-ins never share a budget or a cached response, and no token is stored.
enum ProviderAccount {
    static func key(for request: HTTPRequest) -> String {
        let credential = request.headers.first { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }?.value
            ?? request.headers.first { $0.key.caseInsensitiveCompare("PRIVATE-TOKEN") == .orderedSame }?.value ?? ""
        let digest = SHA256.hash(data: Data(credential.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(request.url.host ?? "")|\(digest)"
    }
}

private actor CountedProviderEdge: HTTPClient {
    let base: any HTTPClient
    let counter: ProviderCallCounter
    let store: TaskStore?
    private var coreQuotaReset: Date?
    private var problem: ProviderAPIProblem?
    let onProblem: @Sendable (ProviderAPIProblem?) async -> Void
    /// The account the last request went to, for the budget line.
    private(set) var account: String?

    init(base: any HTTPClient, counter: ProviderCallCounter, store: TaskStore?,
         onProblem: @escaping @Sendable (ProviderAPIProblem?) async -> Void) {
        self.base = base
        self.counter = counter
        self.store = store
        self.onProblem = onProblem
    }

    /// Note the call in the store: charged, or a 304 (GitHub does not charge those), and
    /// the budget the host reported with it. GitHub says `X-RateLimit-*`, GitLab `RateLimit-*`.
    private func recordBudget(_ request: HTTPRequest, _ response: HTTPResponse) async {
        guard let store else { return }
        let account = ProviderAccount.key(for: request)
        self.account = account
        func number(_ name: String) -> Int? {
            (response.header("X-" + name) ?? response.header(name)).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        let resource = response.header("X-RateLimit-Resource")
        let counts = resource == nil || resource == "core"
        await store.recordCall(account: account, charged: response.statusCode != 304,
                               limit: counts ? number("RateLimit-Limit") : nil,
                               remaining: counts ? number("RateLimit-Remaining") : nil,
                               reset: counts ? number("RateLimit-Reset").map { Date(timeIntervalSince1970: TimeInterval($0)) } : nil)
    }

    func budget() async -> ProviderBudget? {
        guard let store, let account else { return nil }
        return await store.budget(account: account)
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if let reset = coreQuotaReset, reset > .now {
            throw GitPontError.rateLimited(resetAt: reset, retryAfter: nil)
        }
        try await ProviderAccess.agent?.admit()
        await counter.record(ProviderAccess.feature)
        let response: HTTPResponse
        do {
            response = try await base.send(request)
        } catch where Outbox.isConnectivity(error) {
            await report(.unreachable)
            throw error
        }
        await recordBudget(request, response)
        // Leave capacity for other devices and tools sharing this account.
        if response.header("X-RateLimit-Resource") == "core",
           let remaining = response.header("X-RateLimit-Remaining").flatMap(Int.init), remaining <= 250,
           let epoch = response.header("X-RateLimit-Reset").flatMap(TimeInterval.init) {
            let reset = Date(timeIntervalSince1970: epoch)
            if reset > .now { coreQuotaReset = reset }
        }
        if let reset = coreQuotaReset, reset > .now {
            await report(.rateLimited(reset))
        } else if response.statusCode == 429 {
            let delay = response.header("Retry-After").flatMap(TimeInterval.init) ?? 60
            let reset = Date.now.addingTimeInterval(delay)
            coreQuotaReset = reset
            await report(.rateLimited(reset))
        } else if response.statusCode == 401 {
            await report(.authentication)
        } else if (500...599).contains(response.statusCode) {
            await report(.unavailable)
        } else {
            await report(nil)
        }
        return response
    }

    private func report(_ next: ProviderAPIProblem?) async {
        guard problem != next else { return }
        problem = next
        await onProblem(next)
    }
}

enum ProviderAPIProblem: Equatable, Sendable {
    case unreachable, unavailable, authentication, rateLimited(Date)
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
    /// Where responses and their validators outlive the process (`TaskStore`): after a
    /// relaunch, a read that did not change is a 304, which GitHub does not charge, and the
    /// cards under an unchanged listing are not asked for at all.
    private let store: TaskStore?

    init(base: any HTTPClient = UncachedHTTPClient(), counter: ProviderCallCounter, store: TaskStore? = nil,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         onProblem: @escaping @Sendable (ProviderAPIProblem?) async -> Void = { _ in }) {
        self.edge = CountedProviderEdge(base: base, counter: counter, store: store, onProblem: onProblem)
        self.now = now
        self.store = store
    }

    /// The account's call budget as last reported, with this hour's calls.
    func budget() async -> ProviderBudget? { await edge.budget() }

    private func storedKey(_ key: Key) -> String {
        let account = ProviderAccount.key(for: HTTPRequest(method: key.method, url: key.url, headers: key.headers))
        let body = key.body.map { SHA256.hash(data: $0).prefix(8).map { String(format: "%02x", $0) }.joined() } ?? ""
        return "\(account)|\(key.method)|\(key.url.absoluteString)|\(body)|\(key.resource.kind)"
    }

    /// A response kept by an earlier run: never fresh, so it is revalidated, or reused only
    /// when the listing over it is unchanged.
    private func stored(_ key: Key) async -> Entry? {
        guard let store, let found = await store.response(for: storedKey(key)) else { return nil }
        return Entry(response: HTTPResponse(statusCode: found.status, headers: found.headers, body: found.body),
                     validatedAt: -.infinity, listingVersion: found.listingVersion)
    }

    private func persist(_ entry: Entry, for key: Key) async {
        guard let store, (200..<300).contains(entry.response.statusCode), entry.response.body.count <= 1_000_000 else { return }
        let etag = entry.response.header("ETag") ?? ""
        guard !etag.isEmpty || entry.listingVersion != nil else { return }
        await store.storeResponse(TaskStore.CachedResponse(etag: etag, status: entry.response.statusCode, headers: entry.response.headers,
                                                           body: entry.response.body, listingVersion: entry.listingVersion),
                                  for: storedKey(key))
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
        let reusesRecentReads = ProviderAccess.feature == .agentAccess || ProviderAccess.feature == .updates
        let freshness: TimeInterval = reusesRecentReads ? 45 : (resource.kind == .text ? 2 : 0)
        var previous = cache[key]
        if previous == nil, let kept = await stored(key) {
            previous = kept
            remember(kept, for: key)
        }
        if let previous {
            let matchesListing = version != nil && previous.listingVersion == version && previous.response.statusCode != 404
            let recentlyRead = version == nil && time - previous.validatedAt < freshness
            if matchesListing || recentlyRead { return previous.response }
            // Not there last time, and the folder it would be in is unchanged since: still
            // not there. A 404 carries no validator, so asking again is always charged.
            if previous.response.statusCode == 404, let absence = previous.listingVersion,
               absence == parentVersion(of: resource, at: time) { return previous.response }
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
                // A 404 notes the folder above as it was, for `parentVersion` above.
                let entry = Entry(response: response, validatedAt: now(),
                                  listingVersion: response.statusCode == 404 ? parentVersion(of: resource, at: now()) : version)
                remember(entry, for: key)
                await persist(entry, for: key)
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

    /// How long a folder listing confirmed by the host vouches for what is not in it.
    static let absenceWindow: TimeInterval = 60

    /// The listing of the folder a file or folder would be in, when the host confirmed it
    /// within `absenceWindow`: its URL and validator. Any change in the folder changes it.
    private func parentVersion(of resource: ProviderResource, at time: TimeInterval) -> String? {
        guard resource.kind == .listing || resource.kind == .text, !resource.path.isEmpty else { return nil }
        let parent = ProviderResource.parent(resource.path)
        let listings = cache.filter { key, entry in
            key.resource.kind == .listing && key.resource.path == parent && key.resource.repository == resource.repository
                && key.resource.branch == resource.branch && entry.response.statusCode == 200
                && time - entry.validatedAt <= Self.absenceWindow
                && entry.response.header("Link")?.contains("rel=\"next\"") != true
        }
        guard listings.count == 1, let (key, entry) = listings.first, let etag = entry.response.header("ETag") else { return nil }
        return "\(key.url.absoluteString)|\(etag)"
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

    func discard(_ resource: ProviderResource) async {
        let keys = cache.keys.filter { $0.resource == resource }
        for key in keys { forget(key) }
        await store?.removeResponses(keys.map(storedKey))
    }


    func invalidate(_ paths: [ProviderResource]) async {
        let affected = cache.keys.filter { key in paths.contains { key.resource.isAffected(by: $0) } }
        for key in affected { forget(key) }
        await store?.removeResponses(affected.map(storedKey))
        pending = pending.filter { key, _ in !paths.contains { key.resource.isAffected(by: $0) } }
    }
}

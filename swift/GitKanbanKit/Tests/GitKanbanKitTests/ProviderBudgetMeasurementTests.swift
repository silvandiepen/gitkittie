import Foundation
import GitKittieKit
import GitPontCore
import GitPontGitHub
import os
import Testing
@testable import GitKanbanKit

/// How many GitHub API calls the app spends on the things people do most: launching onto a
/// board, relaunching onto it, an hour with the app open, and a burst of edits. The real
/// `AppModel`, outbox and GitPont's GitHub provider run against an HTTP edge that answers
/// like GitHub (contents, GraphQL lane texts, the git data API, ETags and 304s), the same
/// kind of network double `ProviderReadCacheTests` uses. A 304 is not charged by GitHub
/// for an authenticated request, so it is counted apart.
@MainActor
struct ProviderBudgetMeasurementTests {
    @Test func callsForLaunchRelaunchIdleHourAndAnEditBurst() async throws {
        let suite = "ProviderBudget-\(UUID().uuidString)"
        defer { AppModel.removeTestStorage(suite) }
        var files: [String: String] = [
            "README.md": "---\nlanes:\n  - { id: todo, name: Todo, folder: Todo, status: todo }\n  - { id: doing, name: Doing, folder: Doing, status: doing }\n  - { id: done, name: Done, folder: Done, status: done }\n---\n# Tasks\n",
            "Board/README.md": "# Board"
        ]
        for index in 1...40 {
            let lane = ["Todo", "Doing", "Done"][index % 3]
            files["Board/\(lane)/TASK-\(index)-card.md"] = "---\nid: TASK-\(index)\ntitle: Card \(index)\nstatus: \(lane.lowercased())\n---\n# Card \(index)\n\nSome text.\n"
        }
        let edge = GitHubLikeEdge(files: files)
        let repo = AddedRepo(namespace: "test", name: "tasks", branch: "main", isPrivate: true,
                             boards: [SelectedBoard(folder: "Board", name: "Board")])

        func launch() -> AppModel {
            let model = AppModel.testing(suite: suite, keychainService: suite)
            let http = ProviderHTTPClient(base: edge, counter: model.providerCalls, store: model.readCache.store)
            model.connection = ProviderConnection(choice: .github, instance: .github, provider: GitHubProvider(httpClient: http),
                                                  token: suite, login: "test", httpClient: http)
            model.addedRepos = [repo]
            return model
        }

        // Launch onto the board with nothing on this device yet.
        var mark = await edge.mark()
        let first = launch()
        await first.openBoard(repo, folder: "Board")
        #expect(first.allCards.count == 40)
        let cold = await edge.since(mark)

        // Quit and launch again: a new process, so nothing in memory survives.
        mark = await edge.mark()
        let model = launch()
        await model.openBoard(repo, folder: "Board")
        #expect(model.allCards.count == 40)
        let warm = await edge.since(mark)

        // An hour with the app open: the periodic check runs every 240 s.
        mark = await edge.mark()
        model.notifiesBoardChanges = true
        for _ in 0..<15 { await model.checkForNews() }
        let idle = await edge.since(mark)

        // A burst of 20 edits over 5 cards, then the outbox is sent.
        mark = await edge.mark()
        for round in 0..<4 {
            for index in 1...5 {
                guard let card = model.allCards.first(where: { $0.fields.id == "TASK-\(index)" }) else { continue }
                await model.setCardField(card, ["priority": "P\(round)"])
            }
        }
        await model.flushOutbox()
        let burst = await edge.since(mark)
        let text = await edge.files["Board/Todo/TASK-3-card.md"] ?? ""
        #expect(text.contains("priority: P3"))

        // What this costs now (the numbers before the local store: 10, 11, 17 and 45 charged
        // calls, the burst in 4 commits).
        #expect(cold.charged <= 10)
        #expect(warm.charged <= 2)
        #expect(idle.charged <= 2)
        #expect(burst.commits == 1 && burst.charged <= 10)
        print("""
        PROVIDER-BUDGET cold-open: \(cold)
        PROVIDER-BUDGET relaunch-open: \(warm)
        PROVIDER-BUDGET idle-hour: \(idle)
        PROVIDER-BUDGET 20-edit-burst: \(burst)
        """)
        if ProcessInfo.processInfo.environment["PROVIDER_BUDGET_DETAIL"] != nil {
            print("relaunch:", warm.chargedCalls, "\nidle:", idle.chargedCalls, "\nburst:", burst.chargedCalls)
        }
    }
}

extension ProviderBudgetMeasurementTests {
    /// An idle hour with 17 boards added: the app's timer runs a background round every 240 s,
    /// 15 an hour, and what GitHub charges for them stays small. This is the rule behind "the
    /// app must not spend the account's 5,000 calls an hour while nobody looks at it": a round
    /// that re-read every board would cost thousands an hour. An hour cannot be waited for, so
    /// the clocks the app lets a test move are moved (the host client's by 240 s a round, and
    /// the last round's start so the spacing rule lets it through), the snapshot's own 5 s
    /// freshness is waited out for real, and the cost of 4 rounds is scaled to the 15 of an hour.
    @Test func anIdleHourOverSeventeenBoardsStaysUnderTheBudget() async throws {
        let suite = "ProviderBudgetIdle-\(UUID().uuidString)"
        defer { AppModel.removeTestStorage(suite) }
        var files = ["README.md": "---\nlanes:\n  - { id: todo, name: Todo, folder: Todo, status: todo }\n  - { id: done, name: Done, folder: Done, status: done }\n---\n# Tasks\n"]
        let folders = (1...17).map { String(format: "Board%02d", $0) }
        for folder in folders {
            files["\(folder)/README.md"] = "# \(folder)"
            for index in 1...5 {
                files["\(folder)/\(index.isMultiple(of: 2) ? "Todo" : "Done")/\(folder)-\(index).md"] = "---\nid: \(folder)-\(index)\ntitle: Card \(index)\n---\n"
            }
        }
        let edge = GitHubLikeEdge(files: files)
        let repo = AddedRepo(namespace: "test", name: "tasks", branch: "main", isPrivate: true,
                             boards: folders.map { SelectedBoard(folder: $0, name: $0) })
        let model = AppModel.testing(suite: suite, keychainService: suite)
        let uptime = OSAllocatedUnfairLock(initialState: ProcessInfo.processInfo.systemUptime)
        let http = ProviderHTTPClient(base: edge, counter: model.providerCalls, store: model.readCache.store,
                                      now: { uptime.withLock { $0 } })
        model.connection = ProviderConnection(choice: .github, instance: .github, provider: GitHubProvider(httpClient: http),
                                              token: suite, login: "test", httpClient: http)
        model.addedRepos = [repo]
        model.notifiesBoardChanges = true

        // The first round learns every board.
        var mark = await edge.mark()
        await model.checkForNews()
        let learning = await edge.since(mark)

        let rounds = 4
        mark = await edge.mark()
        for _ in 0..<rounds {
            try await Task.sleep(for: .milliseconds(5_200))
            uptime.withLock { $0 += 240 }
            model.lastNewsCheckAt = Date().addingTimeInterval(-240)
            await model.checkForNews()
        }
        let idle = await edge.since(mark)
        let perHour = (idle.charged * 15 + rounds - 1) / rounds
        print("PROVIDER-BUDGET idle-hour-17-boards: first round \(learning); \(rounds) idle rounds \(idle); about \(perHour) charged calls an hour")
        if ProcessInfo.processInfo.environment["PROVIDER_BUDGET_DETAIL"] != nil { print("idle17:", idle.chargedCalls) }
        // Every round has to have asked the host at least once (one look at the branch head
        // covers every board): otherwise the rounds were skipped and this measures nothing.
        #expect(idle.charged + idle.notModified >= rounds, "the rounds looked at the host: \(idle)")
        #expect(perHour <= 60, "an idle hour over 17 boards costs about \(perHour) charged calls")
    }
}

extension ProviderBudgetMeasurementTests {
    /// Launch to a board on screen, with 80 ms per request (a phone on a good connection).
    /// Before the store, a relaunch showed the board when the host had answered; now the
    /// stored board is on screen first and the host's answer replaces it.
    @Test func launchToBoardOnScreen() async throws {
        let suite = "ProviderBudgetTime-\(UUID().uuidString)"
        defer { AppModel.removeTestStorage(suite) }
        var files = ["README.md": "---\nlanes:\n  - { id: todo, name: Todo, folder: Todo, status: todo }\n  - { id: done, name: Done, folder: Done, status: done }\n---\n",
                     "Board/README.md": "# Board"]
        for index in 1...40 { files["Board/\(index.isMultiple(of: 2) ? "Todo" : "Done")/TASK-\(index).md"] = "---\nid: TASK-\(index)\ntitle: Card \(index)\n---\n" }
        let repo = AddedRepo(namespace: "test", name: "tasks", branch: "main", isPrivate: true,
                             boards: [SelectedBoard(folder: "Board", name: "Board")])
        func launch(_ edge: GitHubLikeEdge) -> AppModel {
            let model = AppModel.testing(suite: suite, keychainService: suite)
            let http = ProviderHTTPClient(base: edge, counter: model.providerCalls, store: model.readCache.store)
            model.connection = ProviderConnection(choice: .github, instance: .github, provider: GitHubProvider(httpClient: http),
                                                  token: suite, login: "test", httpClient: http)
            model.addedRepos = [repo]
            return model
        }
        func time(_ model: AppModel) async -> (onScreen: Duration, loaded: Duration) {
            let clock = ContinuousClock()
            let start = clock.now
            let open = Task { await model.openBoard(repo, folder: "Board") }
            var onScreen: Duration?
            var finished = false
            // Poll until the board shows or the open is over. Without the second condition a
            // board that never loads spins here for ever (the suite hung for 20+ minutes).
            Task { await open.value; finished = true }
            while onScreen == nil, !finished {
                if model.board?.columns.isEmpty == false { onScreen = start.duration(to: clock.now) }
                else { try? await Task.sleep(for: .milliseconds(1)) }
            }
            await open.value
            // The open may have finished between two looks: then it shows as it ends.
            if onScreen == nil, model.board?.columns.isEmpty == false { onScreen = start.duration(to: clock.now) }
            #expect(onScreen != nil, "the board never reached the screen")
            return (onScreen ?? .zero, start.duration(to: clock.now))
        }
        let first = GitHubLikeEdge(files: files)
        await first.setLatency(.milliseconds(80))
        let cold = await time(launch(first))
        let second = GitHubLikeEdge(files: files)
        await second.setLatency(.milliseconds(80))
        let warm = await time(launch(second))
        #expect(warm.onScreen < warm.loaded)
        print("PROVIDER-BUDGET launch-to-board: first launch \(cold.onScreen) on screen; relaunch \(warm.onScreen) on screen from the store, \(warm.loaded) until the host's copy was read")
    }
}

/// Calls seen since a mark: charged ones, 304s (not charged), and commits made.
struct CallTally: CustomStringConvertible, Sendable {
    var charged = 0
    var notModified = 0
    var commits = 0
    var chargedCalls: [String] = []
    var description: String { "\(charged) charged calls, \(notModified) not-modified (free), \(commits) commits" }
}

/// Answers like api.github.com for one repository: the contents API (with ETags), the
/// GraphQL lane read, and the git data API a multi-file commit goes through.
actor GitHubLikeEdge: HTTPClient {
    private(set) var files: [String: String]
    private var log: [(status: Int, commit: Bool, call: String)] = []
    /// Starts at a number of its own: the app keeps the tree of a branch head on disk, keyed by
    /// repository and head, so two edges that both started at commit 1 would be served each
    /// other's files (across tests running together, and across runs).
    private var head = Int.random(in: 1_000_000...2_000_000_000)
    private var refusesRefUpdate = false
    private var staged: [[String: Any]] = []

    /// The next fast-forward of the branch is refused, as when someone pushed in between.
    func refuseNextRefUpdate() { refusesRefUpdate = true }

    init(files: [String: String]) { self.files = files }

    func setFile(_ path: String, _ text: String?) { files[path] = text; head += 1 }
    func mark() -> Int { log.count }
    func since(_ mark: Int) -> CallTally {
        var tally = CallTally()
        for entry in log.dropFirst(mark) {
            if entry.status == 304 { tally.notModified += 1 } else { tally.charged += 1; tally.chargedCalls.append(entry.call) }
            if entry.commit { tally.commits += 1 }
        }
        return tally
    }

    /// How long each request takes, as over a real connection.
    private var latency: Duration = .zero
    func setLatency(_ latency: Duration) { self.latency = latency }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if latency > .zero { try await Task.sleep(for: latency) }
        let url = request.url.path
        if url == "/graphql" {
            let query = try #require(try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any])
            let variables = try #require(query["variables"] as? [String: String])
            let expression = try #require(variables["expression"])
            let path = String(expression.split(separator: ":", maxSplits: 1)[1])
            let prefix = path + "/"
            let entries: [[String: Any]] = files.compactMap { file, text in
                guard file.hasPrefix(prefix), !file.dropFirst(prefix.count).contains("/") else { return nil }
                return ["name": String(file.dropFirst(prefix.count)), "type": "blob", "object": ["text": text, "isTruncated": false]]
            }
            return record(try json(["data": ["repository": ["object": ["entries": entries]]]]), request)
        }
        let git = "/repos/test/tasks/git/"
        if url.hasPrefix(git) {
            let rest = String(url.dropFirst(git.count))
            let body = try request.body.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? nil
            switch (request.method, rest) {
            case ("GET", let tree) where tree.hasPrefix("trees/"):
                // The whole repository in one answer (the snapshot read), with an ETag so a
                // repeat is a free 304.
                var entries: [[String: Any]] = []
                var folders = Set<String>()
                for (file, text) in files.sorted(by: { $0.key < $1.key }) {
                    var parts = file.split(separator: "/").map(String.init)
                    parts.removeLast()
                    for end in parts.indices where folders.insert(parts[0...end].joined(separator: "/")).inserted {
                        entries.append(["path": parts[0...end].joined(separator: "/"), "mode": "040000", "type": "tree", "sha": Self.blobSHA("tree:" + parts[0...end].joined(separator: "/"))])
                    }
                    entries.append(["path": file, "mode": "100644", "type": "blob", "sha": Self.blobSHA(text), "size": text.utf8.count])
                }
                var answer = try json(["sha": "t\(head)", "tree": entries, "truncated": false])
                let etag = "\"\(Self.blobSHA(String(decoding: answer.body, as: UTF8.self)))\""
                if request.headers["If-None-Match"] == etag { answer = HTTPResponse(statusCode: 304) } else { answer.headers["ETag"] = etag }
                return record(answer, request)
            case ("GET", let blob) where blob.hasPrefix("blobs/"):
                let id = String(blob.dropFirst("blobs/".count))
                guard let text = files.values.first(where: { Self.blobSHA($0) == id }) else { return record(HTTPResponse(statusCode: 404), request) }
                return record(HTTPResponse(statusCode: 200, body: Data(text.utf8)), request)
            case ("GET", let ref) where ref.hasPrefix("ref/heads/") || ref.hasPrefix("refs/heads/"):
                return record(try json(["ref": "refs/heads/main", "object": ["sha": "c\(head)"]]), request)
            case ("GET", let commit) where commit.hasPrefix("commits/"):
                return record(try json(["sha": "c\(head)", "tree": ["sha": "t\(head)"]]), request)
            case ("POST", "trees"):
                // Applied when the branch moves to the commit (PATCH), not before.
                staged = try #require(body?["tree"] as? [[String: Any]])
                return record(try json(["sha": "t\(head + 1)"]), request)
            case ("POST", "commits"):
                return record(try json(["sha": "c\(head + 1)", "tree": ["sha": "t\(head + 1)"]]), request)
            case ("PATCH", let ref) where ref.hasPrefix("refs/heads/"):
                if refusesRefUpdate {
                    refusesRefUpdate = false
                    return record(try json(["message": "Update is not a fast forward"], status: 422), request)
                }
                head += 1
                for entry in staged {
                    guard let path = entry["path"] as? String else { continue }
                    files[path] = entry["content"] as? String
                }
                staged = []
                return record(try json(["ref": "refs/heads/main", "object": ["sha": "c\(head)"]]), request, commit: true)
            default:
                return record(HTTPResponse(statusCode: 404), request)
            }
        }
        let prefix = "/repos/test/tasks/contents"
        guard url.hasPrefix(prefix) else { return record(HTTPResponse(statusCode: 404), request) }
        let path = String(url.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if request.method == "PUT" {
            let body = try #require(try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any])
            let encoded = try #require(body["content"] as? String)
            let data = try #require(Data(base64Encoded: encoded))
            files[path] = String(decoding: data, as: UTF8.self)
            head += 1
            return record(try json(["commit": ["sha": "c\(head)"]]), request, commit: true)
        }
        if request.method == "DELETE" {
            files[path] = nil
            head += 1
            return record(try json(["commit": ["sha": "c\(head)"]]), request, commit: true)
        }
        let entry: Any
        if let text = files[path] {
            entry = ["path": path, "name": path.split(separator: "/").last.map(String.init) ?? path, "type": "file",
                     "sha": Self.blobSHA(text), "size": text.utf8.count,
                     "content": Data(text.utf8).base64EncodedString(), "encoding": "base64"] as [String: Any]
        } else {
            let parent = path.isEmpty ? "" : path + "/"
            let descendants = files.keys.filter { $0.hasPrefix(parent) }.sorted()
            if descendants.isEmpty { return record(HTTPResponse(statusCode: 404), request) }
            let names = Set(descendants.compactMap { $0.dropFirst(parent.count).split(separator: "/").first.map(String.init) })
            entry = names.sorted().map { name in
                let child = parent + name
                let children = descendants.filter { $0 == child || $0.hasPrefix(child + "/") }
                let signature = children.map { "\($0)=\(files[$0] ?? "")" }.joined(separator: "\n")
                return ["path": child, "name": name, "type": files[child] == nil ? "dir" : "file", "sha": Self.blobSHA(signature)]
            }
        }
        var answer = try json(entry)
        let etag = "\"\(Self.blobSHA(String(decoding: answer.body, as: UTF8.self)))\""
        if request.headers["If-None-Match"] == etag { answer = HTTPResponse(statusCode: 304) } else { answer.headers["ETag"] = etag }
        return record(answer, request)
    }

    private func record(_ response: HTTPResponse, _ request: HTTPRequest, commit: Bool = false) -> HTTPResponse {
        log.append((response.statusCode, commit, "\(request.method) \(request.url.path) \(response.statusCode)"))
        return response
    }

    private func json(_ object: Any, status: Int = 200) throws -> HTTPResponse {
        HTTPResponse(statusCode: status, body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    static func blobSHA(_ text: String) -> String { TaskStore.blobSHA(Data(text.utf8)) }
}

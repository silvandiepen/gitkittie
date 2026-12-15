import Foundation
import GitPontCore
import GitPontGitHub
import os
import Testing
@testable import GitKanbanKit

@MainActor
struct ProviderReadCacheTests {
    @Test func lowCoreQuotaStopsProviderCallsBeforeExhaustion() async throws {
        let reset = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.up) + 60)
        let edge = QuotaEdge(reset: reset)
        let client = ProviderHTTPClient(base: edge, counter: ProviderCallCounter())
        let url = try #require(URL(string: "https://api.example.com/repos"))
        let request = HTTPRequest(method: "GET", url: url)

        _ = try await client.send(request)
        do {
            _ = try await client.send(request)
            Issue.record("Expected the provider quota reserve to stop this request")
        } catch let GitPontError.rateLimited(resetAt, retryAfter) {
            #expect(resetAt == reset)
            #expect(retryAfter == nil)
        }
        #expect(await edge.calls == 1)
    }

    @Test func agentReadsUseTheOpenBoardAndDiscoveryReadsNoCards() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        await fixture.model.openBoard(fixture.repo, folder: "Board")
        #expect(fixture.model.boardCount(fixture.repo, "Board") == 2)

        let before = await fixture.edge.requests.count
        for index in 0..<100 {
            if index.isMultiple(of: 2) {
                let result = try await fixture.call("list_cards", ["board": "tasks/Board"])
                #expect(!result.isError && result.text.contains("One"))
            } else {
                let result = try await fixture.call("get_card", ["board": "tasks/Board", "card": "TASK-1"])
                #expect(!result.isError && result.text.contains("One"))
            }
        }
        let after = await fixture.edge.requests.count
        let burst = await fixture.edge.requests.dropFirst(before).filter { $0.feature == .agentAccess }
        #expect(burst.count <= 2, "\(burst)")

        let boards = try await fixture.call("list_boards", [:])
        #expect(!boards.isError)
        #expect(boards.text.contains("\"cards\" : 2"))
        #expect(boards.text.contains("tasks/Other"))
        let discovery = await fixture.edge.requests.dropFirst(after).filter { $0.feature == .agentAccess }
        #expect(!discovery.isEmpty && discovery.allSatisfy { $0.path == "" })
        let discoveryFinished = await fixture.edge.requests.count
        _ = try await fixture.call("list_boards", [:])
        let repeatDiscovery = await fixture.edge.requests.dropFirst(discoveryFinished).filter { $0.feature == .agentAccess }
        #expect(repeatDiscovery.isEmpty, "\(repeatDiscovery)")

        // The next window validates directory listings and the card via ETag. An
        // unchanged lane does not download its bulk text again.
        fixture.clock.advance(46)
        let result = try await fixture.call("list_cards", ["board": "tasks/Board"])
        #expect(!result.isError)
        let revalidation = await fixture.edge.requests.dropFirst(discoveryFinished).filter { $0.feature == .agentAccess }
        #expect(revalidation.contains { $0.path == "Board/Todo" && $0.status == 304 })
        #expect(!revalidation.contains { $0.method == "POST" })
    }

    @Test func budgetErrorsArePerClientAndOnlyProviderBackedToolsPay() async throws {
        let fixture = Fixture(limit: 1)
        defer { fixture.cleanUp() }
        await fixture.model.openBoard(fixture.repo, folder: "Board")

        #expect(try await !fixture.call("list_boards", [:], client: "first").isError)
        let before = await fixture.edge.requests.count
        #expect(try await !fixture.call("list_cards", ["board": "Board"], client: "first").isError)
        let denied = try await fixture.call("get_card", ["board": "Board", "card": "TASK-1"], client: "first")
        #expect(denied.isError && denied.text.contains("Slow down"))
        #expect(await fixture.edge.requests.dropFirst(before).allSatisfy { $0.feature != .agentAccess })

        #expect(try await !fixture.call("get_card", ["board": "Board", "card": "TASK-1"], client: "second").isError)
        fixture.clock.advance(61)
        #expect(try await !fixture.call("get_card", ["board": "Board", "card": "TASK-1"], client: "first").isError)
    }

    @Test func refreshRevalidatesListingsAndDownloadsOnlyChangedLanes() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        await fixture.model.openBoard(fixture.repo, folder: "Board")
        fixture.model.notifiesBoardChanges = true
        let before = await fixture.edge.requests.count
        fixture.clock.advance(240)
        await fixture.model.checkForNews()
        let periodic = await fixture.edge.requests.dropFirst(before)
        #expect(periodic.contains { $0.path == "Board/Todo" && $0.status == 304 })
        #expect(periodic.contains { $0.path == "Board/review" && $0.status == 304 })
        #expect(!periodic.contains { $0.path.hasSuffix("review.md") || $0.path.contains("TASK-") || $0.method == "POST" }, "\(periodic)")
        #expect(fixture.model.reviewInbox.flatMap(\.requests).count == 1)

        let afterPeriodic = await fixture.edge.requests.count
        await fixture.edge.setFile("Board/Todo/TASK-1-one.md", Fixture.card("TASK-1", "Edited", "todo"))
        await fixture.model.openBoard(fixture.repo, folder: "Board")
        let reload = await fixture.edge.requests.dropFirst(afterPeriodic)
        #expect(reload.filter { $0.method == "POST" }.map(\.path) == ["Board/Todo"])
        #expect(fixture.model.board?.columns.first?.cards.first?.fields.title == "Edited")
    }

    @Test func writeInvalidatesItsCardAndLaneAndMetricsCountTheEdgeByFeature() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        await fixture.model.openBoard(fixture.repo, folder: "Board")
        #expect(try await !fixture.call("get_card", ["board": "Board", "card": "TASK-1"]).isError)
        #expect(try await !fixture.call("get_card", ["board": "Board", "card": "TASK-2"]).isError)
        let before = await fixture.edge.requests.count

        let write = try await fixture.call("update_card", [
            "board": "Board", "card": "TASK-1", "agent": "test", "fields": ["title": "Updated"]
        ])
        #expect(!write.isError, "\(write.text)")
        let result = try await fixture.call("get_card", ["board": "Board", "card": "TASK-1"])
        #expect(!result.isError && result.text.contains("Updated"))
        _ = try await fixture.call("get_card", ["board": "Board", "card": "TASK-2"])
        let requests = await fixture.edge.requests.dropFirst(before)
        #expect(!requests.contains { $0.path.contains("TASK-2") || ($0.method == "POST" && $0.path == "Board/Done") }, "\(requests)")
        #expect(requests.filter { $0.method == "PUT" }.count == 1)

        try await fixture.model.outbox.enqueue(repoKey: fixture.repo.id, kind: .write, path: "notes.md",
                                               message: "Write notes", data: Data("Notes".utf8))
        #expect(await fixture.model.flushOutbox() == 1)
        let totals = await fixture.model.providerCalls.totals
        #expect(totals[.appRefresh, default: 0] > 0)
        #expect(totals[.agentAccess, default: 0] > 0)
        #expect(totals[.reviewInbox, default: 0] > 0)
        #expect(totals[.outbox, default: 0] > 0)
        #expect(totals.values.reduce(0, +) == (await fixture.edge.requests.count))
    }

    @MainActor private struct Fixture {
        let suite = "ProviderReadCache-\(UUID().uuidString)"
        let clock = TestClock()
        let edge: CountingEdge
        let model: AppModel
        let repo: AddedRepo
        let dispatcher: MCPDispatcher

        init(limit: Int = 30) {
            edge = CountingEdge(files: [
                "README.md": """
                ---
                lanes:
                  - { id: todo, name: Todo, folder: Todo, status: todo }
                  - { id: done, name: Done, folder: Done, status: done }
                ---
                # Tasks
                """,
                "Board/README.md": "# Board",
                "Board/Todo/TASK-1-one.md": Self.card("TASK-1", "One", "todo"),
                "Board/Done/TASK-2-two.md": Self.card("TASK-2", "Two", "done"),
                "Other/README.md": "# Other",
                "Board/review/check/review.md": "---\nid: check\ntitle: Check\n---\n# Check\n",
            ])
            model = AppModel.testing(suite: suite, keychainService: suite)
            let clock = clock
            let http = ProviderHTTPClient(base: edge, counter: model.providerCalls, now: { clock.time })
            model.connection = ProviderConnection(choice: .github, instance: .github, provider: GitHubProvider(httpClient: http),
                                                  token: "test", login: "test", httpClient: http)
            model.agentProviderBudget = AgentProviderBudget(limit: limit, now: { clock.time })
            repo = AddedRepo(namespace: "test", name: "tasks", branch: "main", isPrivate: true,
                             boards: [SelectedBoard(folder: "Board", name: "Board")])
            model.addedRepos = [repo]
            dispatcher = model.makeAgentDispatcher()
        }

        static func card(_ id: String, _ title: String, _ status: String) -> String {
            "---\nid: \(id)\ntitle: \(title)\nstatus: \(status)\n---\n# \(title)\n"
        }

        func call(_ tool: String, _ arguments: [String: Any], client: String = "test-client") async throws -> (isError: Bool, text: String) {
            let request = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]
            ])
            let reply = try #require(await dispatcher.respond(to: request, client: client))
            let message = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
            let result = try #require(message["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: String]])
            return (try #require(result["isError"] as? Bool), try #require(content.first?["text"]))
        }

        func cleanUp() { AppModel.removeTestStorage(suite) }
    }
}

private actor QuotaEdge: HTTPClient {
    let reset: Date
    private(set) var calls = 0

    init(reset: Date) { self.reset = reset }

    func send(_ request: HTTPRequest) -> HTTPResponse {
        calls += 1
        return HTTPResponse(statusCode: 200, headers: [
            "X-RateLimit-Resource": "core",
            "X-RateLimit-Remaining": "250",
            "X-RateLimit-Reset": String(Int(reset.timeIntervalSince1970))
        ])
    }
}

private struct TestClock: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0.0)
    var time: TimeInterval { lock.withLock { ProcessInfo.processInfo.systemUptime + $0 } }
    func advance(_ seconds: TimeInterval) { lock.withLock { $0 += seconds } }
}

private actor CountingEdge: HTTPClient {
    struct Request: Sendable {
        let method: String
        let path: String
        let status: Int
        let feature = ProviderAccess.feature
    }

    private var files: [String: String]
    private(set) var requests: [Request] = []

    init(files: [String: String]) { self.files = files }

    func setFile(_ path: String, _ text: String) { files[path] = text }

    func send(_ request: HTTPRequest) throws -> HTTPResponse {
        if request.url.path == "/graphql" {
            let json = try #require(try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any])
            let variables = try #require(json["variables"] as? [String: String])
            let expression = try #require(variables["expression"])
            let path = String(expression.split(separator: ":", maxSplits: 1)[1])
            let prefix = path + "/"
            let entries: [[String: Any]] = files.compactMap { file, text in
                guard file.hasPrefix(prefix), !file.dropFirst(prefix.count).contains("/") else { return nil }
                return ["name": String(file.dropFirst(prefix.count)), "type": "blob", "object": ["text": text, "isTruncated": false]]
            }
            requests.append(Request(method: "POST", path: path, status: 200))
            return try response(["data": ["repository": ["object": ["entries": entries]]]])
        }
        let url = request.url.path
        let prefix = "/repos/test/tasks/contents"
        guard url.hasPrefix(prefix) else {
            Issue.record("Unexpected fixture request \(request.method) \(url)")
            return HTTPResponse(statusCode: 404)
        }
        let path = String(url.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if request.method == "PUT" {
            let json = try #require(try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [String: Any])
            let encoded = try #require(json["content"] as? String)
            let data = try #require(Data(base64Encoded: encoded))
            files[path] = String(decoding: data, as: UTF8.self)
            requests.append(Request(method: "PUT", path: path, status: 200))
            return try response(["commit": ["sha": "saved"]])
        }
        let entry: Any
        if let text = files[path] {
            entry = ["path": path, "name": path.split(separator: "/").last.map(String.init) ?? path,
                     "type": "file", "sha": String(text.hashValue), "size": text.utf8.count,
                     "content": Data(text.utf8).base64EncodedString(), "encoding": "base64"] as [String: Any]
        } else {
            let parent = path.isEmpty ? "" : path + "/"
            let descendants = files.keys.filter { $0.hasPrefix(parent) }.sorted()
            if descendants.isEmpty {
                requests.append(Request(method: "GET", path: path, status: 404))
                return HTTPResponse(statusCode: 404)
            }
            let names = Set(descendants.compactMap { $0.dropFirst(parent.count).split(separator: "/").first.map(String.init) })
            entry = names.sorted().map { name in
                let child = parent + name
                let children = descendants.filter { $0 == child || $0.hasPrefix(child + "/") }
                let signature = children.map { files[$0] ?? "" }.joined(separator: "\n")
                return ["path": child, "name": name, "type": files[child] == nil ? "dir" : "file", "sha": String(signature.hashValue)]
            }
        }
        var answer = try response(entry)
        let etag = "\"\(answer.body.hashValue)\""
        if request.headers["If-None-Match"] == etag { answer = HTTPResponse(statusCode: 304) }
        else { answer.headers["ETag"] = etag }
        requests.append(Request(method: "GET", path: path, status: answer.statusCode))
        return answer
    }

    private func response(_ object: Any) throws -> HTTPResponse {
        HTTPResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }
}

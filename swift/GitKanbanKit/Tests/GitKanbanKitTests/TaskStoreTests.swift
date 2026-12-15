import Foundation
import GitKittieKit
import GitPontCore
import GitPontGitHub
import Testing
@testable import GitKanbanKit

struct TaskStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gk-store-\(UUID().uuidString)", isDirectory: true)
    private var url: URL { directory.appendingPathComponent("tasks.sqlite") }

    private static func card(_ id: String, _ title: String, status: String = "todo", due: String? = nil,
                             assignee: String? = nil, tags: [String] = [], body: String = "Body") -> Data {
        var lines = ["---", "id: \(id)", "title: \(title)", "status: \(status)"]
        if let due { lines.append("due: \(due)") }
        if let assignee { lines.append("assignee: \(assignee)") }
        if !tags.isEmpty { lines.append("tags: [\(tags.joined(separator: ", "))]") }
        lines += ["---", "", body, ""]
        return Data(lines.joined(separator: "\n").utf8)
    }

    @Test func filesListingsAndCardsRoundTrip() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(url: url)
        let entries = [BoardFileEntry(name: "A-1.md", path: "Board/Todo/A-1.md", kind: .file)]
        await store.storeListing(repo: "r", directory: "Board/Todo", entries: entries)
        await store.storeFile(repo: "r", path: "Board/Todo/A-1.md", data: Self.card("A-1", "First", due: "2026-12-10", assignee: "sil", tags: ["ios"]))
        await store.storeFile(repo: "r", path: "Board/README.md", data: Data("# Board".utf8))

        // A second connection (another process) reads what the first wrote.
        let other = TaskStore(url: url)
        #expect(await other.listing(repo: "r", directory: "Board/Todo") == entries)
        #expect(await other.file(repo: "r", path: "Board/README.md") == Data("# Board".utf8))
        #expect(await other.texts(repo: "r", in: "Board/Todo").keys.sorted() == ["A-1.md"])
        let card = try #require(await other.card(repo: "r", path: "Board/Todo/A-1.md"))
        #expect(card.id == "A-1" && card.title == "First" && card.board == "Board" && card.lane == "Todo")
        #expect(card.due == "2026-12-10" && card.assignee == "sil" && card.labels == ["ios"] && !card.pending)
        #expect(await other.card(repo: "r", path: "Board/README.md") == nil, "a README is not a card")
        #expect(await other.cardsDue(through: "2026-12-31").map(\.id) == ["A-1"])
        #expect(await other.cards(assignee: "sil").map(\.id) == ["A-1"])

        // A card no longer in its lane's listing is gone from the index.
        await store.storeListing(repo: "r", directory: "Board/Todo", entries: [])
        #expect(await other.card(repo: "r", path: "Board/Todo/A-1.md") == nil)
    }

    @Test func historyComesFromLocalEditsAndFromChangesSeenInGit() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(url: url)
        await store.storeFile(repo: "r", path: "B/Todo/A-1.md", data: Self.card("A-1", "First"))
        // The same copy again (a refresh where nothing changed) is no history.
        await store.storeFile(repo: "r", path: "B/Todo/A-1.md", data: Self.card("A-1", "First"))
        #expect(await store.history(repo: "r", cardID: "A-1").isEmpty)

        // Changed on this device: shown at once, pending, with who did it.
        await store.recordLocalWrite(repo: "r", path: "B/Todo/A-1.md", data: Self.card("A-1", "Renamed"), who: "sil")
        #expect(await store.card(repo: "r", path: "B/Todo/A-1.md")?.pending == true)

        // Moved to another lane on this device: the same card, its history goes on.
        await store.recordLocalWrite(repo: "r", path: "B/Done/A-1.md", data: Self.card("A-1", "Renamed", status: "done"), who: "sil")
        await store.recordLocalWrite(repo: "r", path: "B/Todo/A-1.md", data: nil, who: "sil")

        // Sent: the host's copy is this device's, so nothing new.
        await store.storeFile(repo: "r", path: "B/Done/A-1.md", data: Self.card("A-1", "Renamed", status: "done"))
        #expect(await store.card(repo: "r", path: "B/Done/A-1.md")?.pending == false)
        // Someone else changes it; a refresh sees that in git.
        await store.storeFile(repo: "r", path: "B/Done/A-1.md", data: Self.card("A-1", "Renamed", status: "done", assignee: "mara"))

        let history = await store.history(repo: "r", cardID: "A-1")
        let lines = history.map { "\($0.origin) \($0.field): \($0.old ?? "-") → \($0.new ?? "-") \($0.who ?? "")" }
        #expect(lines == [
            "local title: First → Renamed sil",
            "local lane: Todo → Done sil",
            "local status: todo → done sil",
            "git assignee: - → mara "
        ], "\(lines)")
        #expect(await store.card(repo: "r", path: "B/Done/A-1.md")?.pending == false)
    }

    @Test func fullTextSearchMatchesIdsTitlesBodiesAndLabels() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(url: url)
        await store.storeFile(repo: "r", path: "B/Todo/GKT-1.md", data: Self.card("GKT-1", "Offline sync", body: "Use SQLite for the store"))
        await store.storeFile(repo: "r", path: "B/Todo/GKT-2.md", data: Self.card("GKT-2", "Dark mode", tags: ["design"]))
        await store.storeFile(repo: "s", path: "C/Doing/MAIL-9.md", data: Self.card("MAIL-9", "Søk in mail", body: "Café search"))

        #expect(await store.search("sqlite").map(\.id) == ["GKT-1"])
        #expect(await store.search("dark mo").map(\.id) == ["GKT-2"], "the last word is a prefix")
        #expect(await store.search("design").map(\.id) == ["GKT-2"])
        #expect(await store.search("GKT 2").map(\.id) == ["GKT-2"])
        #expect(await store.search("cafe").map(\.id) == ["MAIL-9"], "accents do not matter")
        #expect(await store.search("\" OR *").isEmpty, "query syntax is not passed through")
        // A deleted card is no longer found.
        await store.removeFile(repo: "r", path: "B/Todo/GKT-1.md")
        #expect(await store.search("sqlite").isEmpty)
    }

    @Test func aDamagedFileIsRebuiltAndTheOutboxIsUntouched() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outbox = Outbox(directory: directory.appendingPathComponent("Outbox"))
        try await outbox.enqueue(repoKey: "r", kind: .write, path: "B/Todo/A-1.md", message: "Update A-1", data: Self.card("A-1", "Mine"))
        try Data(repeating: 0x5A, count: 8_192).write(to: url)

        let store = TaskStore(url: url)
        await store.storeFile(repo: "r", path: "B/Todo/A-2.md", data: Self.card("A-2", "After"))
        #expect(await store.card(repo: "r", path: "B/Todo/A-2.md")?.title == "After")
        #expect(await outbox.operations().map(\.path) == ["B/Todo/A-1.md"], "a change waiting to be sent is not in the store")
    }

    @Test func twoConnectionsWriteAtTheSameTime() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = TaskStore(url: url)
        let second = TaskStore(url: url)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                let store = index.isMultiple(of: 2) ? first : second
                group.addTask {
                    await store.storeFile(repo: "r", path: "B/Todo/C-\(index).md", data: Self.card("C-\(index)", "Card \(index)"))
                    await store.recordCall(account: "a", charged: true, limit: 5_000, remaining: 5_000 - index, reset: nil)
                }
            }
        }
        #expect(await first.diagnostics().cards == 200)
        #expect(await second.budget(account: "a").callsThisHour == 200)
    }

    @Test func budgetIsLowBelowAFifthAndExhaustedBelowATwentieth() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(url: url)
        let reset = Date().addingTimeInterval(1_800)
        await store.recordCall(account: "a", charged: true, limit: 5_000, remaining: 3_000, reset: reset)
        await store.recordCall(account: "a", charged: false, limit: nil, remaining: nil, reset: nil)
        var budget = await store.budget(account: "a")
        #expect(budget.callsThisHour == 1 && budget.freeThisHour == 1 && !budget.isLow)
        await store.recordCall(account: "a", charged: true, limit: 5_000, remaining: 900, reset: reset)
        budget = await store.budget(account: "a")
        #expect(budget.isLow && !budget.isExhausted)
        await store.recordCall(account: "a", charged: true, limit: 5_000, remaining: 200, reset: reset)
        #expect(await store.budget(account: "a").isExhausted)
    }

    @Test func combinedMessageNamesTheFirstTwoChanges() {
        func operation(_ message: String, _ path: String, _ kind: OutboxOperation.Kind = .write) -> OutboxOperation {
            OutboxOperation(id: UUID().uuidString, repoKey: "r", kind: kind, path: path, message: message, createdAt: Date(),
                            state: .pending, note: nil, attempts: 0)
        }
        #expect(Outbox.combinedMessage([operation("Update GKT-7", "B/T/GKT-7.md"), operation("Update GKT-7", "B/T/GKT-7.md")]) == "Update GKT-7")
        let message = Outbox.combinedMessage([
            operation("Move GKT-3 to Done", "B/Done/GKT-3.md"), operation("Move GKT-3 to Done", "B/Todo/GKT-3.md", .delete),
            operation("Update GKT-7", "B/T/GKT-7.md"), operation("Label GKT-8", "B/T/GKT-8.md"),
            operation("Comment on GKT-9", "B/T/GKT-9.md")
        ])
        #expect(message.hasPrefix("Tasks: move GKT-3, update GKT-7 (+2)\n\n"))
        #expect(message.contains("Label GKT-8") && message.contains("Comment on GKT-9"))
    }
}

/// The store under the real app model, against an HTTP edge that answers like GitHub.
@MainActor
struct TaskStoreAppTests {
    private static let files: [String: String] = {
        var files = [
            "README.md": "---\nlanes:\n  - { id: todo, name: Todo, folder: Todo, status: todo }\n  - { id: done, name: Done, folder: Done, status: done }\n---\n# Tasks\n",
            "Board/README.md": "# Board"
        ]
        for index in 1...6 {
            files["Board/Todo/TASK-\(index)-card.md"] = "---\nid: TASK-\(index)\ntitle: Card \(index)\nstatus: todo\n---\n# Card \(index)\n"
        }
        return files
    }()

    private struct Fixture {
        let suite = "TaskStoreApp-\(UUID().uuidString)"
        let edge = GitHubLikeEdge(files: TaskStoreAppTests.files)
        let repo = AddedRepo(namespace: "test", name: "tasks", branch: "main", isPrivate: true,
                             boards: [SelectedBoard(folder: "Board", name: "Board")])

        @MainActor func launch(over edge: GitHubLikeEdge? = nil) -> AppModel {
            let model = AppModel.testing(suite: suite, keychainService: suite)
            let http = ProviderHTTPClient(base: edge ?? self.edge, counter: model.providerCalls, store: model.readCache.store)
            model.connection = ProviderConnection(choice: .github, instance: .github, provider: GitHubProvider(httpClient: http),
                                                  token: suite, login: "sil", httpClient: http)
            model.addedRepos = [repo]
            return model
        }

        @MainActor func cleanUp() { AppModel.removeTestStorage(suite) }
    }

    @Test func aRelaunchShowsTheStoredBoardBeforeAskingTheHost() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        await fixture.launch().openBoard(fixture.repo, folder: "Board")

        // The relaunched app's own connection: what the first one still does in the
        // background does not count against it.
        let relaunched = GitHubLikeEdge(files: TaskStoreAppTests.files)
        let model = fixture.launch(over: relaunched)
        let stored = try #require(await model.storedBoard(fixture.repo, folder: "Board"))
        #expect(stored.board.columns.first?.cards.count == 6)
        let asked = await relaunched.since(0)
        #expect(asked.charged + asked.notModified == 0, "nothing was asked of the host")
        #expect(await model.searchStoredTasks("card 4").map(\.id) == ["TASK-4"])
        #expect(await model.storageStatus().lastSync != nil)
    }

    @Test func aBurstOfEditsAndMovesIsOneCommitWithEveryEditKept() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.launch()
        await model.openBoard(fixture.repo, folder: "Board")
        let done = try #require(model.board?.columns.last?.lane)
        for index in 1...3 {
            let card = try #require(model.allCards.first { $0.fields.id == "TASK-\(index)" })
            await model.setCardField(card, ["priority": "P1"])
            let edited = try #require(model.allCards.first { $0.fields.id == "TASK-\(index)" })
            await model.moveCard(edited, to: done)
        }
        // Shown at once, before anything is sent.
        #expect(model.board?.columns.last?.cards.count == 3)
        let mark = await fixture.edge.mark()
        await model.flushOutbox()
        #expect(await fixture.edge.since(mark).commits == 1)
        let files = await fixture.edge.files
        #expect(files["Board/Todo/TASK-1-card.md"] == nil)
        #expect(files["Board/Done/TASK-1-card.md"]?.contains("priority: P1") == true)
        #expect(await model.outbox.operations().isEmpty)
        let history = await model.history(of: try #require(model.allCards.first { $0.fields.id == "TASK-2" }))
        #expect(history.contains { $0.field == "priority" && $0.new == "P1" && $0.who == "sil" })
        #expect(history.contains { $0.field == "lane" && $0.old == "Todo" && $0.new == "Done" })
    }

    @Test func aBatchTheHostRefusesIsSentChangeByChangeAndNothingIsLost() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.launch()
        await model.openBoard(fixture.repo, folder: "Board")
        for index in 1...3 {
            let card = try #require(model.allCards.first { $0.fields.id == "TASK-\(index)" })
            await model.setCardField(card, ["assignee": "mara"])
        }
        // Someone pushed in between: the branch moved, so the batch's fast-forward is refused.
        await fixture.edge.refuseNextRefUpdate()
        await model.flushOutbox()
        let files = await fixture.edge.files
        for index in 1...3 {
            #expect(files["Board/Todo/TASK-\(index)-card.md"]?.contains("assignee: mara") == true, "TASK-\(index)")
        }
        #expect(await model.outbox.operations().isEmpty)
    }
}

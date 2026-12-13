import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// A source that can be switched to "no connection" or "refuses writes", and counts what
/// actually reached it.
private actor SwitchableSource: BatchWritable {
    enum Mode { case online, offline, refusing }
    private let inner = InMemoryBoardSource(files: ["Board/1. To do/existing.md": "---\nid: existing\n---\n"])
    private var mode: Mode = .online
    private(set) var writes: [String] = []
    private(set) var batches: [[String]] = []
    private(set) var listings: [String] = []

    func set(_ mode: Mode) { self.mode = mode }

    private func check() throws {
        switch mode {
        case .online: return
        case .offline: throw URLError(.notConnectedToInternet)
        case .refusing: throw BoardSourceError(message: "Refused by the server.")
        }
    }

    func list(_ directory: String) async throws -> [BoardFileEntry] {
        listings.append(directory)
        try check()
        return await inner.list(directory)
    }
    func readText(_ path: String) async throws -> String { try check(); return try await inner.readText(path) }
    func readData(_ path: String) async throws -> Data { try check(); return try await inner.readData(path) }
    func write(path: String, text: String, message: String) async throws {
        try check(); writes.append(path); await inner.write(path: path, text: text, message: message)
    }
    func writeData(path: String, data: Data, message: String) async throws {
        try check(); writes.append(path)
        if let text = String(data: data, encoding: .utf8) { await inner.write(path: path, text: text, message: message) }
        else { await inner.writeData(path: path, data: data, message: message) }
    }
    func delete(path: String, message: String) async throws { try check(); writes.append("-" + path); await inner.delete(path: path, message: message) }
    func writeTexts(_ texts: [String: String], message: String) async throws -> Bool {
        try await writeFiles(texts.mapValues { Data($0.utf8) }, message: message)
    }
    func writeFiles(_ files: [String: Data], message: String) async throws -> Bool {
        try check()
        batches.append(files.keys.sorted())
        for (path, data) in files {
            if let text = String(data: data, encoding: .utf8) { await inner.write(path: path, text: text, message: message) }
            else { await inner.writeData(path: path, data: data, message: message) }
        }
        return true
    }
    func deleteFiles(_ paths: [String], message: String) async throws -> Bool { false }
}

final class OutboxTests: XCTestCase {
    private var directory: URL!
    private var remote: SwitchableSource!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("gk-outbox-\(UUID().uuidString)", isDirectory: true)
        remote = SwitchableSource()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func outbox() -> Outbox { Outbox(directory: directory.appendingPathComponent("Outbox")) }

    private func source(_ outbox: Outbox) -> OutboxSource {
        OutboxSource(base: remote, outbox: outbox, repoKey: "repo",
                     cache: ReadCache(directory: directory.appendingPathComponent("Cache")), saved: {})
    }

    private func flush(_ outbox: Outbox) async -> Int {
        let remote = remote!
        return await outbox.flush(resolve: { _ in remote }, changed: {})
    }

    func testQueuedTextWritesShareOneCommitAfterReconnect() async throws {
        let outbox = outbox()
        let source = source(outbox)
        let files = (1...4).map { "Board/1. To do/task-\($0).md" }
        for file in files { try await source.write(path: file, text: file, message: "Add task") }
        await remote.set(.offline)
        let sentOffline = await flush(outbox)
        XCTAssertEqual(sentOffline, 0)
        let pending = await outbox.operations()
        XCTAssertEqual(pending.map(\.state), Array(repeating: .pending, count: 4))

        await remote.set(.online)
        let sent = await flush(outbox)
        let batches = await remote.batches
        let singles = await remote.writes
        XCTAssertEqual(sent, 4)
        XCTAssertEqual(batches, [files])
        XCTAssertTrue(singles.isEmpty)
    }

    @MainActor
    func testDatedTasksAppearFromTheDurableQueueBeforeAnyRemoteRead() async throws {
        let suite = "gk-calendar-\(UUID())"
        defer { AppModel.removeTestStorage(suite) }
        let model = AppModel.testing(suite: suite, keychainService: "gk-calendar-tests")
        await model.loadDemo()
        model.source = source(model.outbox)
        let lane = try XCTUnwrap(model.board?.columns.first { $0.lane.id == "to-do" }?.lane)
        async let first = model.createTask(title: "First booking", lane: lane, priority: nil, type: nil,
                                           assignee: nil, due: "2026-12-01", body: "")
        async let second = model.createTask(title: "Second booking", lane: lane, priority: nil, type: nil,
                                            assignee: nil, due: "2026-12-01", body: "")
        let ids = await [first, second].compactMap { $0 }
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(model.allCards.filter { ids.contains($0.fields.id) }.compactMap(\.fields.due),
                       ["2026-12-01", "2026-12-01"])
        XCTAssertEqual(Set(model.syncItems.compactMap { $0.newTask?.cardID }), Set(ids))
        let listings = await remote.listings
        let writes = await remote.writes
        XCTAssertTrue(listings.isEmpty)
        XCTAssertTrue(writes.isEmpty)
    }

    func testCalendarSyncSharesTheIdCheckAndProtectsAnOccupiedNumber() async throws {
        let queue = outbox()
        let source = source(queue)
        let occupied = "Board/1. To do/BOARD-001-existing.md"
        try await remote.write(path: occupied, text: "Server task", message: "Agent created a task")
        for id in ["BOARD-001", "BOARD-002", "BOARD-003"] {
            try await source.writeNewTask(path: "Board/1. To do/\(id)-queued.md", text: "Local task \(id)", message: "Add \(id)",
                                          task: .init(cardID: id, boardFolder: "Board", laneFolders: ["1. To do"]))
        }
        try await source.writeData(path: "Board/attachments/BOARD-001/shot.png", data: Data([1]), message: "Attach an image")

        let sent = await flush(queue)
        XCTAssertEqual(sent, 2)
        let listings = await remote.listings
        XCTAssertEqual(listings, ["Board/1. To do"])
        let savedOnServer = try await remote.readText(occupied)
        XCTAssertEqual(savedOnServer, "Server task")
        let remaining = await queue.operations()
        XCTAssertEqual(remaining.map(\.state), [.failed, .pending])
        let refused = try XCTUnwrap(remaining.first)
        XCTAssertTrue(refused.note?.contains("already exists") == true)
        try await queue.discard(refused.id)
        let afterDiscard = await queue.operations()
        XCTAssertTrue(afterDiscard.isEmpty)
    }

    func testAgentUpdatesShareOneCommit() async throws {
        let board = AgentBoard(source: remote, folder: "Board")
        let entries = (1...4).map { ["kind": "progress", "title": "Progress update", "text": "Milestone \($0)"] }
        let posted = try await board.postUpdateBatch(entries, agent: "test")

        let batches = await remote.batches
        XCTAssertEqual(batches, [posted.map(\.path).sorted()])
        let updates = try await board.listUpdates()
        XCTAssertEqual(Set(updates.map(\.text)), Set(entries.compactMap { $0["text"] }))
        XCTAssertEqual(Set(updates.compactMap(\.title)), Set(entries.compactMap { $0["text"] }))
    }

    func testAWriteIsVisibleAtOnceAndSentLater() async throws {
        let outbox = outbox()
        let source = source(outbox)
        try await source.write(path: "Board/1. To do/new.md", text: "hello", message: "Add task new")
        try await source.writeData(path: "Board/attachments/new/shot.png", data: Data([1, 2, 3]), message: "Attach shot.png")

        // Nothing has reached the server, but reads already include it.
        let sentSoFar = await remote.writes
        XCTAssertEqual(sentSoFar, [])
        let names = try await source.list("Board/1. To do").map(\.name).sorted()
        XCTAssertEqual(names, ["existing.md", "new.md"])
        let text = try await source.readText("Board/1. To do/new.md")
        XCTAssertEqual(text, "hello")
        let folders = try await source.list("Board").map(\.name).sorted()
        XCTAssertEqual(folders, ["1. To do", "attachments"], "a folder that only exists in the outbox is listed")
        let attachments = try await source.list("Board/attachments/new").map(\.name)
        XCTAssertEqual(attachments, ["shot.png"])

        let sent = await flush(outbox)
        XCTAssertEqual(sent, 2)
        // Both changes were waiting together, so they went out as one commit.
        let batches = await remote.batches
        XCTAssertEqual(batches, [["Board/1. To do/new.md", "Board/attachments/new/shot.png"]])
        let left = await outbox.operations()
        XCTAssertTrue(left.isEmpty)
        let receipts = await outbox.receipts()
        XCTAssertEqual(receipts.map(\.message), ["Attach shot.png", "Add task new"])
    }

    func testOfflineKeepsEverythingWaitingAndTheBoardReadable() async throws {
        let outbox = outbox()
        let source = source(outbox)
        _ = try await source.list("Board/1. To do")            // read once while online
        _ = try await source.readText("Board/1. To do/existing.md")

        await remote.set(.offline)
        try await source.write(path: "Board/1. To do/offline.md", text: "made offline", message: "Add task offline")
        let names = try await source.list("Board/1. To do").map(\.name).sorted()
        XCTAssertEqual(names, ["existing.md", "offline.md"], "the last listing plus what was made offline")
        let cached = try await source.readText("Board/1. To do/existing.md")
        XCTAssertTrue(cached.contains("id: existing"))

        let sentOffline = await flush(outbox)
        XCTAssertEqual(sentOffline, 0)
        let waiting = await outbox.operations()
        XCTAssertEqual(waiting.map(\.state), [.pending])
        XCTAssertEqual(waiting.first?.note, "Waiting for a connection.")

        // A relaunch (a new Outbox over the same folder) still has it, and sends it once online.
        await remote.set(.online)
        let relaunched = self.outbox()
        let sent = await flush(relaunched)
        XCTAssertEqual(sent, 1)
        let writes = await remote.writes
        XCTAssertEqual(writes, ["Board/1. To do/offline.md"])
    }

    func testARefusedWriteFailsHoldsBackItsFileAndCanBeRetriedOrDiscarded() async throws {
        let outbox = outbox()
        let source = source(outbox)
        await remote.set(.refusing)
        try await source.write(path: "Board/1. To do/a.md", text: "one", message: "Add task a")
        try await source.write(path: "Board/1. To do/a.md", text: "two", message: "Update a")
        try await source.write(path: "Board/1. To do/b.md", text: "bee", message: "Add task b")
        _ = await flush(outbox)
        var states = await outbox.operations().map(\.state)
        XCTAssertEqual(states, [.failed, .pending, .failed], "the second write to a.md waits behind the refused one")

        await remote.set(.online)
        let untouched = await flush(outbox)
        XCTAssertEqual(untouched, 0, "a refused write is not retried by itself")

        let failed = await outbox.operations()
        try await outbox.retry(failed[0].id)
        try await outbox.discard(failed[2].id)
        let sent = await flush(outbox)
        XCTAssertEqual(sent, 2)
        states = await outbox.operations().map(\.state)
        XCTAssertEqual(states, [])
        // The two writes to a.md went out together, as one commit of its last version.
        let batches = await remote.batches
        XCTAssertEqual(batches.last, ["Board/1. To do/a.md"])
        let final = try await source.readText("Board/1. To do/a.md")
        XCTAssertEqual(final, "two")
    }

    func testAnUnsentDeleteHidesTheFile() async throws {
        let outbox = outbox()
        let source = source(outbox)
        try await source.delete(path: "Board/1. To do/existing.md", message: "Delete existing")
        let names = try await source.list("Board/1. To do").map(\.name)
        XCTAssertEqual(names, [])
        do {
            _ = try await source.readText("Board/1. To do/existing.md")
            XCTFail("a deleted file must not read")
        } catch {}
        _ = await flush(outbox)
        let writes = await remote.writes
        XCTAssertEqual(writes, ["-Board/1. To do/existing.md"])
    }
}

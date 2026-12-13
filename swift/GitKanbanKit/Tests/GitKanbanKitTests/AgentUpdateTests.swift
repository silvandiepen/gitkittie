import XCTest
import TasksAgentTools
import TasksCLIKit
@testable import GitKanbanKit

final class AgentUpdateTests: XCTestCase {
    func testLegacyUpdateDecodesWithoutRichFields() throws {
        let json = #"{"timestamp":"2026-11-28T10:30:00Z","agent":"codex","kind":"progress","text":"Format complete"}"#
        let update = try AgentUpdateFormat.decode(Data(json.utf8))
        XCTAssertEqual(update.text, "Format complete")
        XCTAssertNil(update.title)
        XCTAssertNil(update.detail)
        XCTAssertNil(update.images)
        XCTAssertEqual(update.displayTitle, "Format complete")
        XCTAssertNil(update.displaySummary)
    }

    func testStatusTitlesUseTheFirstSpecificSentenceAndKeepTheSummary() {
        let update = AgentUpdate(timestamp: "", agent: "codex", cardID: "ARV-1", kind: .progress,
                                 text: "The dock now keeps its size. Window resizing still needs testing.",
                                 title: "Progres Update")
        XCTAssertEqual(update.displayTitle, "The dock now keeps its size")
        XCTAssertEqual(update.displaySummary, update.text)
        XCTAssertEqual(AgentUpdateFormat.specificTitle(" Progress Bar ", summary: update.text), "Progress Bar")
        XCTAssertEqual(AgentUpdateFormat.specificTitle(nil, summary: "## Progress Update\n\n**Village paths** now follow terrain."),
                       "Village paths now follow terrain")
        XCTAssertThrowsError(try AgentBoard.updateTitle("In progress", summary: "Status update."))
    }

    func testPostedUpdateStoresTheDerivedTitle() async throws {
        let board = AgentBoard(source: InMemoryBoardSource(files: [:]), folder: "Board")
        let posted = try await board.postUpdate(card: nil, kind: .progress, text: "Docking layout verified.",
                                                agent: "codex", title: "Progress update")
        XCTAssertEqual(posted.update.title, "Docking layout verified")
        let loaded = try await board.listUpdates()
        XCTAssertEqual(loaded.first?.title, "Docking layout verified")
    }

    func testStructuredUpdatePersistsItsImageBesideTheEntry() async throws {
        let source = InMemoryBoardSource(files: [:])
        let board = AgentBoard(source: source, folder: "Board")
        let image = TaskImage(data: Data([1, 2, 3]), fileExtension: "png")
        let posted = try await board.postUpdate(card: nil, kind: .progress, text: "The new layout is ready.",
            agent: "codex", title: "Review layout", detail: "## Results\nBoth platforms build.", images: [image])

        let images = try XCTUnwrap(posted.update.images)
        let path = try XCTUnwrap(images.first)
        XCTAssertTrue(AgentUpdateFormat.isImagePath(path))
        XCTAssertFalse(AgentUpdateFormat.isImagePath("updates/2026-11-29/../image.png"))
        let savedImage = try await source.readData("Board/" + path)
        XCTAssertEqual(savedImage, image.data)
        let loaded = try await board.listUpdates()
        XCTAssertEqual(loaded, [posted.update])
    }

    func testUpdateFormatRoundTripsAndUsesDistinctAppendPaths() throws {
        let entry = AgentUpdate(timestamp: "2026-11-28T10:30:00Z", agent: "codex", cardID: "GITKITTIE-146", kind: .progress, text: "Format complete")
        XCTAssertEqual(try AgentUpdateFormat.decode(AgentUpdateFormat.encode(entry)), entry)
        let first = AgentUpdateFormat.path(for: entry, uniqueID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let second = AgentUpdateFormat.path(for: entry, uniqueID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasPrefix("updates/2026-11-28/"))
    }

    func testConcurrentAgentAppendsUseSeparateFiles() async throws {
        let updates = ["herma", "codex"].map { handle in
            AgentUpdate(timestamp: "2026-11-28T10:30:00Z", agent: handle, cardID: "GITKITTIE-146", kind: .progress, text: "Working")
        }
        let paths = await withTaskGroup(of: String.self, returning: [String].self) { group in
            for update in updates { group.addTask { AgentUpdateFormat.path(for: update) } }
            var paths: [String] = []
            for await path in group { paths.append(path) }
            return paths
        }
        XCTAssertEqual(Set(paths).count, 2)
        XCTAssertTrue(paths.allSatisfy { $0.hasPrefix("updates/2026-11-28/") })
    }

    func testFeedOrderingAndFilters() {
        let entries = [
            AgentUpdate(timestamp: "2026-11-28T10:00:00Z", agent: "herma", cardID: "A-1", kind: .progress, text: "old"),
            AgentUpdate(timestamp: "2026-11-28T11:00:00Z", agent: "codex", cardID: "A-1", kind: .blocked, text: "new"),
            AgentUpdate(timestamp: "2026-11-28T12:00:00Z", agent: "codex", cardID: "A-2", kind: .question, text: "question")
        ]
        XCTAssertEqual(AgentUpdateFormat.ordered(entries).map(\.text), ["question", "new", "old"])
        XCTAssertEqual(AgentUpdateFormat.filtered(entries, agent: "codex", kind: .blocked).map(\.text), ["new"])
    }

    @MainActor
    func testInboxMarksPersistAndIdentifyEachPostedFile() async throws {
        let suite = "gk-updates-inbox-\(UUID())"
        defer { AppModel.removeTestStorage(suite) }
        let model = AppModel.testing(suite: suite, keychainService: suite)
        let source = InMemoryBoardSource(files: [:])
        let board = AgentBoard(source: source, folder: "Board")
        let first = try await board.postUpdate(card: nil, kind: .progress, text: "Same text", agent: "codex")
        let otherPath = AgentUpdateFormat.path(for: first.update)
        try await source.write(path: "Board/" + otherPath,
                               text: String(decoding: AgentUpdateFormat.encode(first.update), as: UTF8.self),
                               message: "Add a separate update")
        let entries = try await board.listUpdateEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.map(\.update), [first.update, first.update])
        let items = entries.map { BoardAgentUpdate(boardID: "folder|Board", boardName: "Board", update: $0.update, path: $0.path) }
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
        model.agentUpdates = items
        XCTAssertEqual(model.unseenUpdateCount, 2)

        model.setUpdatesSeen(true, ids: Set(items.map(\.id)))
        model.setUpdatesSeen(false, ids: [items[1].id])
        XCTAssertEqual(model.unseenUpdateCount, 1)
        let restored = AppModel.testing(suite: suite, keychainService: suite)
        restored.loadSeenState()
        restored.agentUpdates = items
        XCTAssertFalse(restored.isUpdateUnseen(items[0]))
        XCTAssertTrue(restored.isUpdateUnseen(items[1]))
    }

    @MainActor
    func testInboxLoadsRecentDaysAndReadsOlderFilesOnlyWhenRequested() async throws {
        let suite = "gk-update-pages-\(UUID())"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            AppModel.removeTestStorage(suite)
            try? FileManager.default.removeItem(at: root)
        }
        func write(day: Int, valid: Bool = true) throws {
            let date = String(format: "2026-11-%02d", day)
            let directory = root.appendingPathComponent("Board/updates/\(date)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let update = AgentUpdate(timestamp: "\(date)T08:00:00Z", agent: "codex", cardID: nil,
                                     kind: .progress, text: "Result \(day)")
            let data = valid ? try AgentUpdateFormat.encode(update) : Data("invalid".utf8)
            try data.write(to: directory.appendingPathComponent("update.json"))
        }
        for day in 1...7 { try write(day: day, valid: day != 1) }
        let model = AppModel.testing(suite: suite, keychainService: suite)
        model.addedRepos = [AddedRepo(namespace: "folder", name: "Projects", branch: "", isPrivate: true,
                                    boards: [SelectedBoard(folder: "Board", name: "Board")],
                                    kind: .localFolder(path: root.path, bookmark: nil))]
        await model.loadAgentUpdates()
        XCTAssertEqual(model.agentUpdates.map(\.update.text), ["Result 7", "Result 6", "Result 5"])
        XCTAssertTrue(model.hasOlderAgentUpdates)
        XCTAssertNil(model.agentUpdatesRefreshWarning)
        let firstID = try XCTUnwrap(model.agentUpdates.first?.id)
        model.setUpdatesSeen(true, ids: [firstID])

        await model.loadOlderAgentUpdates()
        XCTAssertEqual(model.agentUpdates.map(\.update.text), (2...7).reversed().map { "Result \($0)" })
        XCTAssertEqual(model.unseenUpdateCount, 5)
        XCTAssertNil(model.agentUpdatesRefreshWarning)
        await model.loadOlderAgentUpdates()
        XCTAssertTrue(model.hasOlderAgentUpdates)
        XCTAssertNotNil(model.agentUpdatesRefreshWarning)

        try write(day: 1)
        await model.loadOlderAgentUpdates()
        XCTAssertEqual(model.agentUpdates.count, 7)
        XCTAssertFalse(model.hasOlderAgentUpdates)
        XCTAssertNil(model.agentUpdatesRefreshWarning)
        await model.loadAgentUpdates()
        XCTAssertEqual(model.agentUpdates.count, 7)
        XCTAssertEqual(model.unseenUpdateCount, 6)
        XCTAssertFalse(model.hasOlderAgentUpdates)
    }

    func testMCPAndCLIExposeUpdatePosting() throws {
        XCTAssertTrue(AgentTools.all.contains { $0.name == "post_update" })
        let (invocation, _) = try Commands.parse(["update-post", "--board", "Tasks", "--agent", "codex", "--kind", "progress", "--card", "A-1", "Reached milestone"], environment: [:])
        guard case .run(let plan) = invocation else { return XCTFail("Expected a CLI invocation") }
        XCTAssertEqual(plan.tool, "post_update")
        XCTAssertEqual(plan.arguments["kind"], .string("progress"))
        XCTAssertEqual(plan.arguments["card"], .string("A-1"))
        XCTAssertEqual(plan.arguments["text"], .string("Reached milestone"))
    }

    func testCLIIncludesTitleDetailAndImages() throws {
        let input = InputSources(stdin: { Data() }, file: { Data($0.utf8) })
        let (invocation, _) = try Commands.parse(["update-post", "--board", "Tasks", "--agent", "codex",
            "--kind", "progress", "--title", "Update title", "--detail-file", "Details", "--image", "screenshot", "Summary"],
            input: input)
        guard case .run(let plan) = invocation else { return XCTFail("Expected a CLI invocation") }
        XCTAssertEqual(plan.arguments["title"], .string("Update title"))
        XCTAssertEqual(plan.arguments["text"], .string("Summary"))
        XCTAssertEqual(plan.arguments["detail"], .string("Details"))
        XCTAssertEqual(plan.arguments["images"], .array([.string(Data("screenshot".utf8).base64EncodedString())]))
    }
}

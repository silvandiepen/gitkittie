import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// Swiping a task to the next or previous lane (GITKITTIE-144) and favourite boards pinned at
/// the top of the project list (GITKITTIE-153), over a real folder board.
@MainActor
final class LaneSwipeAndFavoritesTests: XCTestCase {
    private var root: URL!
    private var suite: String!
    private var repo: AddedRepo!

    private func lane(_ id: String, _ folder: String, backlog: Bool = false) -> Lane {
        Lane(id: id, name: id, folder: folder, status: id, backlog: backlog)
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gk-lane-swipe-\(UUID().uuidString)", isDirectory: true)
        suite = "gk-lane-swipe-tests-\(UUID().uuidString)"
        try write("README.md", """
        ---
        config: board
        lanes:
          - { id: todo, name: To do, folder: "1. To do", status: todo }
          - { id: in-progress, name: In Progress, folder: "2. In Progress", status: in-progress }
          - { id: done, name: Done, folder: "5. Done", status: done, terminal: true }
        ---
        """)
        for folder in ["Pets", "Amesh", "Zed"] {
            try write("\(folder)/README.md", "---\nconfig: project\nproject: \(folder)\nlanes: []\n---\n")
            try write("\(folder)/1. To do/\(folder.uppercased())-001-first.md", CardText.make(id: "\(folder.uppercased())-001", title: "First", project: folder, status: "todo"))
            for lane in ["2. In Progress", "5. Done"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("\(folder)/\(lane)"), withIntermediateDirectories: true)
            }
        }
        repo = AddedRepo(namespace: "folder", name: "tasks", branch: "", isPrivate: true,
                         boards: ["Pets", "Amesh", "Zed"].map { SelectedBoard(folder: $0, name: $0) },
                         kind: .localFolder(path: root.path, bookmark: nil))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        AppModel.removeTestStorage(suite)
    }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func files(_ folder: String, _ lane: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("\(folder)/\(lane)").path)) ?? []).sorted()
    }

    private func model() -> AppModel {
        let app = AppModel.testing(suite: suite, keychainService: "gk-lane-swipe-tests")
        app.addedRepos = [repo]
        return app
    }

    // MARK: Swipe

    func testTheNeighbourIsTheNextRealLaneAndNothingPastTheEnds() {
        let lanes = [lane("todo", "1"), lane("doing", "2"), lane("done", "3"), lane("later", "9", backlog: true), lane("_u", "")]
        func id(_ from: String, _ d: LaneSwipe) -> String? { LaneSwipe.neighbour(of: lanes.first { $0.id == from }, in: lanes, d)?.id }
        XCTAssertEqual(id("todo", .forward), "doing")
        XCTAssertEqual(id("doing", .forward), "done")
        XCTAssertEqual(id("doing", .back), "todo")
        XCTAssertNil(id("done", .forward), "the backlog is not the next lane")
        XCTAssertNil(id("todo", .back))
        XCTAssertEqual(id("later", .forward), "todo", "a backlog task joins the pipeline")
        XCTAssertNil(id("later", .back))
        XCTAssertNil(id("_u", .back))
        XCTAssertNil(LaneSwipe.neighbour(of: nil, in: [], .forward))
    }

    func testSwipingMovesTheTaskFileAndItsStatusOneLaneAtATime() async throws {
        let app = model()
        await app.openBoard(repo, folder: "Pets")
        app.stopWatching()
        var card = try XCTUnwrap(app.allCards.first)
        XCTAssertEqual(app.swipeTarget(of: card, .forward)?.id, "in-progress")
        XCTAssertNil(app.swipeTarget(of: card, .back))

        let moved = await app.swipe(card, .forward)
        XCTAssertEqual(moved?.id, "in-progress")
        XCTAssertNil(app.errorMessage)
        XCTAssertEqual(files("Pets", "1. To do"), [])
        XCTAssertEqual(files("Pets", "2. In Progress").count, 1)
        let text = try String(contentsOf: root.appendingPathComponent("Pets/2. In Progress/\(files("Pets", "2. In Progress")[0])"), encoding: .utf8)
        XCTAssertTrue(text.contains("status: in-progress"))

        card = try XCTUnwrap(app.allCards.first)
        let again = await app.swipe(card, .forward)
        XCTAssertEqual(again?.id, "done")
        card = try XCTUnwrap(app.allCards.first)
        let none = await app.swipe(card, .forward)
        XCTAssertNil(none, "Done is the last lane")
        let back = await app.swipe(card, .back)
        XCTAssertEqual(back?.id, "in-progress")
        XCTAssertEqual(files("Pets", "2. In Progress").count, 1)
        XCTAssertEqual(files("Pets", "5. Done"), [])
    }

    func testKeyboardMovesGoOneLaneAndDoneSkipsToTheEndAndBoardShortcutsFollowFavourites() async throws {
        let app = model()
        await app.openBoard(repo, folder: "Pets")
        app.stopWatching()
        app.selectedCard = app.allCards.first
        let next = await app.moveSelectedCard(.forward)
        XCTAssertEqual(next?.id, "in-progress")
        XCTAssertEqual(app.selectedCard?.fields.status, "in-progress", "the selection follows the card")
        let back = await app.moveSelectedCard(.back)
        XCTAssertEqual(back?.id, "todo")
        let done = await app.moveSelectedCardToDone()
        XCTAssertEqual(done?.id, "done")
        XCTAssertEqual(files("Pets", "5. Done").count, 1)
        let again = await app.moveSelectedCardToDone()
        XCTAssertNil(again, "already there")

        // ⌃1 is the first favourite, then the other boards in sidebar order.
        app.setFavorite(repo.boards[2], in: repo, true)
        XCTAssertEqual(app.boardShortcutTargets.map(\.board.folder), ["Zed", "Pets", "Amesh"])
        let opened = await app.openBoardShortcut(1)
        XCTAssertTrue(opened)
        XCTAssertEqual(app.activeBoardFolder, "Zed")
        let missing = await app.openBoardShortcut(9)
        XCTAssertFalse(missing)
        XCTAssertEqual(app.neighbourBoard(.forward)?.board.folder, "Pets")
        app.showAllTasksHome()
        XCTAssertTrue(app.isShowingAllTasks)
    }

    // MARK: Favourites

    func testFavouritesPinInNameOrderAndUnpinningTakesThemOffAgain() throws {
        let app = model()
        XCTAssertEqual(app.favoriteBoards.count, 0)
        app.setFavorite(repo.boards[2], in: repo, true)   // Zed
        app.setFavorite(repo.boards[1], in: repo, true)   // Amesh
        XCTAssertEqual(app.favoriteBoards.map(\.board.name), ["Amesh", "Zed"])
        XCTAssertEqual(app.unpinnedBoards(of: app.addedRepos[0]).map(\.name), ["Pets"], "pinned boards are not listed twice")
        app.setFavorite(repo.boards[2], in: repo, false)
        XCTAssertEqual(app.favoriteBoards.map(\.board.name), ["Amesh"])
        XCTAssertEqual(app.unpinnedBoards(of: app.addedRepos[0]).map(\.name), ["Pets", "Zed"])
        app.setFavorite(repo.boards[1], in: repo, false)
        XCTAssertTrue(app.favoriteBoards.isEmpty)
    }

    func testAFavouriteSurvivesRestartsAndTheBoardPickerAndOldListsStillRead() throws {
        let app = model()
        app.setFavorite(repo.boards[0], in: repo, true)
        let data = try XCTUnwrap(app.defaults.data(forKey: "gitkanban.addedReposV2"))
        let restored = try JSONDecoder().decode([AddedRepo].self, from: data)
        XCTAssertEqual(FavoriteBoard.ordered(restored).map(\.board.name), ["Pets"])
        // Re-picking boards hands over names and folders only: the pin stays.
        app.setBoards(repo.boards.map { SelectedBoard(folder: $0.folder, name: $0.name) }, for: repo.id)
        XCTAssertEqual(app.favoriteBoards.map(\.board.name), ["Pets"])
        // A list saved before favourites existed has no such key and reads back unpinned.
        let old = #"[{"namespace":"folder","name":"t","branch":"","isPrivate":true,"boards":[{"folder":"A","name":"A","laneCount":0,"memberCount":0,"hasBacklog":false}]}]"#
        let decoded = try JSONDecoder().decode([AddedRepo].self, from: Data(old.utf8))
        XCTAssertFalse(decoded[0].boards[0].isFavorite)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("favorite"), "stored only when set")
    }

    func testTheSameNameInTwoReposOrdersByRepoAndFavouritesSpanRepos() {
        var a = AddedRepo(namespace: "o", name: "b-repo", branch: "main", isPrivate: false, boards: [SelectedBoard(folder: "X", name: "Tasks")])
        var b = AddedRepo(namespace: "o", name: "a-repo", branch: "main", isPrivate: false,
                          boards: [SelectedBoard(folder: "X", name: "Tasks"), SelectedBoard(folder: "Y", name: "alpha")])
        a.boards[0].isFavorite = true
        b.boards[0].isFavorite = true
        b.boards[1].isFavorite = true
        XCTAssertEqual(FavoriteBoard.ordered([a, b]).map { "\($0.repo.name)/\($0.board.name)" }, ["a-repo/alpha", "a-repo/Tasks", "b-repo/Tasks"])
    }
}

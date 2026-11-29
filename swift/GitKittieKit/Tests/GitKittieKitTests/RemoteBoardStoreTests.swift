import XCTest
@testable import GitKittieKit

/// A `BoardFileSource` backed by an on-disk directory, used to prove the async
/// remote loader produces byte-identical boards to the disk `BoardStore`.
private struct DiskFileSource: BoardFileSource {
    let root: URL

    func list(_ directory: String) async throws -> [BoardFileEntry] {
        let dir = directory.isEmpty ? root : root.appendingPathComponent(directory)
        let urls = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: []
        )
        return urls.map { url in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let name = url.lastPathComponent
            let path = directory.isEmpty ? name : "\(directory)/\(name)"
            return BoardFileEntry(name: name, path: path, kind: isDir ? .directory : .file)
        }
    }

    func readText(_ path: String) async throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}

private actor RequestCounter {
    private(set) var listed: [String] = []
    private(set) var treeRequests = 0
    func didList(_ path: String) { listed.append(path) }
    func didListTree() { treeRequests += 1 }
}

private struct TreeCountingFileSource: TreeListingSource {
    let base: DiskFileSource
    let counter: RequestCounter
    func list(_ directory: String) async throws -> [BoardFileEntry] {
        await counter.didList(directory)
        return try await base.list(directory)
    }
    func readText(_ path: String) async throws -> String { try await base.readText(path) }
    func listFiles(under directory: String) async -> [BoardFileEntry]? {
        await counter.didListTree()
        let baseURL = directory.isEmpty ? base.root : base.root.appendingPathComponent(directory)
        guard let enumerator = FileManager.default.enumerator(at: baseURL, includingPropertiesForKeys: [.isDirectoryKey]) else { return nil }
        return enumerator.compactMap { value in
            guard let url = value as? URL,
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false else { return nil }
            let relative = String(url.path.dropFirst(base.root.path.count + 1))
            return BoardFileEntry(name: url.lastPathComponent, path: relative, kind: .file)
        }
    }
}

final class RemoteBoardStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitkittie-remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, to relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeTree() throws {
        try write("""
        ---
        lanes:
          - id: backlog
            name: Backlog
            folder: "0. Backlog"
            status: backlog
            backlog: true
          - id: todo
            name: To do
            folder: "1. To do"
            status: todo
          - id: done
            name: Done
            folder: "2. Done"
            status: done
            terminal: true
        priorities:
          - id: P0
          - id: P1
        ---

        # Tasks
        """, to: "README.md")

        try write("""
        ---
        config: project
        project: Alpha
        ---

        # Alpha
        """, to: "Alpha/README.md")

        try write("---\nid: A-1\ntitle: One\nstatus: todo\npriority: P1\norder: \"2\"\n---\n\n# One", to: "Alpha/1. To do/A-1.md")
        try write("---\nid: A-2\ntitle: Two\nstatus: todo\npriority: P1\norder: \"10\"\n---\n\n# Two", to: "Alpha/1. To do/A-2.md")
        try write("---\nid: B-1\ntitle: Backlog one\nstatus: backlog\n---\n\n# Backlog one", to: "Alpha/0. Backlog/B-1.md")
        // Skipped files.
        try write("# ignore", to: "Alpha/1. To do/README.md")
        try write("# ignore", to: "Alpha/1. To do/00-OVERVIEW.md")
    }

    func testRemoteWorkspaceMatchesDisk() async throws {
        try makeTree()
        let disk = try BoardStore.loadWorkspace(at: root)
        let remote = try await RemoteBoardStore.loadWorkspace(source: DiskFileSource(root: root))

        XCTAssertEqual(remote.rootConfig.lanes.map(\.id), disk.rootConfig.lanes.map(\.id))
        XCTAssertEqual(remote.projects.map(\.name), disk.projects.map(\.name))
        // The backlog flag survives the remote round-trip.
        XCTAssertTrue(remote.rootConfig.lanes.first { $0.id == "backlog" }?.isBacklog == true)
    }

    func testRemoteProjectBoardMatchesDisk() async throws {
        try makeTree()
        let source = DiskFileSource(root: root)
        let workspace = try await RemoteBoardStore.loadWorkspace(source: source)
        let alpha = try XCTUnwrap(workspace.projects.first)

        let remote = try await RemoteBoardStore.loadProjectBoard(
            source: source, project: alpha, rootConfig: workspace.rootConfig
        )
        let disk = try BoardStore.loadProjectBoard(
            root: root,
            project: try XCTUnwrap(try BoardStore.loadWorkspace(at: root).projects.first),
            rootConfig: workspace.rootConfig
        )

        XCTAssertEqual(remote.columns.map(\.lane.id), disk.columns.map(\.lane.id))
        for (r, d) in zip(remote.columns, disk.columns) {
            XCTAssertEqual(r.cards.map { $0.fields.id }, d.cards.map { $0.fields.id }, "lane \(r.lane.id)")
        }
        // Numeric order: order "2" sorts before order "10".
        let todo = try XCTUnwrap(remote.columns.first { $0.lane.id == "todo" })
        XCTAssertEqual(todo.cards.map { $0.fields.id }, ["A-1", "A-2"])
        // Backlog cards load into the backlog lane.
        let backlog = try XCTUnwrap(remote.columns.first { $0.lane.id == "backlog" })
        XCTAssertEqual(backlog.cards.map { $0.fields.id }, ["B-1"])
    }

    func testTreeLoadReplacesPerLaneDirectoryRequests() async throws {
        try makeTree()
        let workspace = try await RemoteBoardStore.loadWorkspace(source: DiskFileSource(root: root))
        let project = try XCTUnwrap(workspace.projects.first)
        let counter = RequestCounter()
        let source = TreeCountingFileSource(base: DiskFileSource(root: root), counter: counter)

        _ = try await RemoteBoardStore.loadProjectBoard(source: source, project: project, rootConfig: workspace.rootConfig)

        let lists = await counter.listed
        let treeRequests = await counter.treeRequests
        XCTAssertEqual(treeRequests, 1)
        XCTAssertEqual(lists.filter { $0 == "Alpha/0. Backlog" || $0 == "Alpha/1. To do" }.count, 0)
        // The board has three lanes. Before the tree path, loading the board needed the
        // project listing plus three lane listings (4). It now needs the project listing
        // plus one recursive tree request (2).
        XCTAssertEqual(lists.count + treeRequests, 2)
        XCTAssertEqual(4 - (lists.count + treeRequests), 2, "two of four listing requests were eliminated")
    }

    /// A nested board (`Tasks/GitKit`) whose own README leaves `lanes: []` must inherit
    /// the lanes from its parent board config (`Tasks/README.md`) — not the repo root —
    /// so its cards land in the inherited lane columns instead of "uncategorised".
    func testNestedBoardInheritsParentLanes() async throws {
        // Repo root README has NO lanes — the board config lives one level down.
        try write("---\ntitle: Repo\n---\n\n# Repo", to: "README.md")
        try write("""
        ---
        config: board
        lanes:
          - id: todo
            name: To do
            folder: "1. To do"
            status: todo
          - id: done
            name: Done
            folder: "2. Done"
            status: done
            terminal: true
        ---

        # Tasks
        """, to: "Tasks/README.md")
        // The project inherits by leaving lanes empty.
        try write("---\nconfig: project\nproject: GitKittie\nlanes: []\n---\n\n# GitKittie", to: "Tasks/GitKit/README.md")
        try write("---\nid: G-1\ntitle: One\nstatus: todo\n---\n\n# One", to: "Tasks/GitKit/1. To do/G-1.md")
        try write("---\nid: G-2\ntitle: Two\nstatus: done\n---\n\n# Two", to: "Tasks/GitKit/2. Done/G-2.md")

        let source = DiskFileSource(root: root)
        let loaded = try await RemoteBoardStore.loadBoard(source: source, folder: "Tasks/GitKit", loadBacklog: true)

        // Inherited the parent board's lanes, not the empty repo root.
        XCTAssertEqual(loaded.rootConfig.lanes.map(\.id), ["todo", "done"])
        XCTAssertEqual(loaded.board.config.lanes.map(\.id), ["todo", "done"])
        // Cards are categorised into their inherited lanes — nothing uncategorised.
        XCTAssertTrue(loaded.board.uncategorised.isEmpty)
        let todo = try XCTUnwrap(loaded.board.columns.first { $0.lane.id == "todo" })
        XCTAssertEqual(todo.cards.map { $0.fields.id }, ["G-1"])
        let done = try XCTUnwrap(loaded.board.columns.first { $0.lane.id == "done" })
        XCTAssertEqual(done.cards.map { $0.fields.id }, ["G-2"])

        // taskCount uses the same inherited config.
        let count = try await RemoteBoardStore.taskCount(source: source, folder: "Tasks/GitKit")
        XCTAssertEqual(count, 2)
    }
}

final class CardTitleTests: XCTestCase {
    func testACardWithInvalidYAMLKeepsItsFields() {
        // The unquoted colon in the title makes the frontmatter invalid YAML.
        let text = "---\nid: PETS-7\ntitle: Check: a follow-up question\nproject: Pets\nstatus: todo\npriority: P2\ntags: [a, b]\nupdated_at: 2026-11-08T10:00:00Z\n---\n\n# Check\n"
        let card = BoardStore.parseCard(text: text, fileName: "PETS-7-check.md", fieldSource: nil)
        XCTAssertEqual(card.fields.title, "Check: a follow-up question")
        XCTAssertEqual(card.fields.id, "PETS-7")
        XCTAssertEqual(card.fields.status, "todo")
        XCTAssertEqual(card.fields.priority, "P2")
        XCTAssertEqual(card.fields.updatedAt, "2026-11-08T10:00:00Z")
    }

    func testACardWithoutATitleUsesItsHeadingThenItsFileName() {
        let heading = BoardStore.parseCard(text: "---\nid: A-1\n---\n\nIntro\n\n# Feed the cat\n", fileName: "A-1.md", fieldSource: nil)
        XCTAssertEqual(heading.fields.title, "Feed the cat")
        let named = BoardStore.parseCard(text: "Just some notes.\n", fileName: "walk-the-dog.md", fieldSource: nil)
        XCTAssertEqual(named.fields.title, "walk the dog")
        let quoted = BoardStore.parseCard(text: "---\ntitle: \"Kept: as written\"\n---\n", fileName: "x.md", fieldSource: nil)
        XCTAssertEqual(quoted.fields.title, "Kept: as written")
    }
}

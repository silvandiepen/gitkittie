import Foundation
import GitKittieKit
import GitPontCore
import GitPontGitHub
import XCTest
@testable import GitKanbanKit

/// A GitHub that serves one repository from memory and counts what it is asked, by kind.
/// Answers like the real API for the four requests a snapshot read makes; a directory
/// listing (`/contents`) is counted too, because a snapshot read must not make any.
private final class FakeGitHub: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: String] = [:]
    private var commit = 1
    private var counts: [String: Int] = [:]
    var treeIsTruncated = false

    var head: String { lock.withLock { String(format: "%040x", commit) } }

    func set(_ path: String, _ text: String) { lock.withLock { files[path] = text } }
    func remove(_ path: String) { lock.withLock { files[path] = nil } }
    /// Every change is a new commit, as a push is.
    func push() { lock.withLock { commit += 1 } }
    func count(_ kind: String) -> Int { lock.withLock { counts[kind, default: 0] } }
    var total: Int { lock.withLock { counts.values.reduce(0, +) } }
    func resetCounts() { lock.withLock { counts = [:] } }
    func blobID(of path: String) -> String? {
        lock.withLock { files[path].map { RepositorySnapshot.blobID(of: Data($0.utf8)) } }
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let path = request.url.path
        let prefix = "/repos/o/r/"
        guard path.hasPrefix(prefix) || path == "/graphql" else { return HTTPResponse(statusCode: 404) }
        let kind: String
        var body = Data()
        if path.hasPrefix(prefix + "git/ref/heads/") {
            kind = "head"
            body = Data(#"{"ref":"refs/heads/main","object":{"sha":"\#(head)","type":"commit"}}"#.utf8)
        } else if path.hasPrefix(prefix + "git/trees/") {
            kind = "tree"
            body = tree()
        } else if path.hasPrefix(prefix + "git/blobs/") {
            kind = "blob"
            let id = String(path.dropFirst((prefix + "git/blobs/").count))
            let found = lock.withLock { files.values.first { RepositorySnapshot.blobID(of: Data($0.utf8)) == id } }
            guard let found else { lock.withLock { counts["blob", default: 0] += 1 }; return HTTPResponse(statusCode: 404) }
            body = Data(found.utf8)
        } else if path == "/graphql" {
            kind = "graphql"
            body = folderTexts(request)
        } else {
            kind = "contents"
            lock.withLock { counts[kind, default: 0] += 1 }
            return HTTPResponse(statusCode: 404)
        }
        lock.withLock { counts[kind, default: 0] += 1 }
        return HTTPResponse(statusCode: 200, headers: ["X-RateLimit-Remaining": "4000"], body: body)
    }

    private func tree() -> Data {
        lock.withLock {
            var entries: [[String: Any]] = []
            var folders = Set<String>()
            for path in files.keys {
                var parts = path.split(separator: "/").map(String.init)
                parts.removeLast()
                for depth in parts.indices { folders.insert(parts[...depth].joined(separator: "/")) }
            }
            for folder in folders { entries.append(["path": folder, "mode": "040000", "type": "tree", "sha": "tree-\(folder.hashValue)"]) }
            for (path, text) in files {
                entries.append(["path": path, "mode": "100644", "type": "blob", "size": text.utf8.count,
                                "sha": RepositorySnapshot.blobID(of: Data(text.utf8))])
            }
            entries.sort { ($0["path"] as? String ?? "") < ($1["path"] as? String ?? "") }
            return try! JSONSerialization.data(withJSONObject: ["sha": "t", "tree": entries, "truncated": treeIsTruncated])
        }
    }

    /// The GraphQL folder read: every file directly in the folder named by `expression`.
    private func folderTexts(_ request: HTTPRequest) -> Data {
        let parsed = (try? JSONSerialization.jsonObject(with: request.body ?? Data())) as? [String: Any]
        let variables = parsed?["variables"] as? [String: String]
        let folder = (variables?["expression"] ?? "").split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
        let entries: [[String: Any]] = lock.withLock {
            files.filter { $0.key.hasPrefix(folder + "/") && !$0.key.dropFirst(folder.count + 1).contains("/") }
                .map { ["name": String($0.key.dropFirst(folder.count + 1)), "type": "blob", "object": ["text": $0.value, "isTruncated": false]] }
        }
        return try! JSONSerialization.data(withJSONObject: ["data": ["repository": ["object": ["entries": entries]]]])
    }
}

final class RepositorySnapshotTests: XCTestCase {
    private var work: URL!
    private let lanes = ["0. Backlog", "1. To do", "2. In Progress", "3. In Review", "4. Testing", "5. Done"]

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: work) }

    /// `boards` boards of six lanes, each lane holding `cards` cards, under a root README that defines the lanes.
    private func makeRepository(boards: Int, cards: Int) -> FakeGitHub {
        let fake = FakeGitHub()
        let laneYAML = zip(["backlog", "to-do", "in-progress", "in-review", "testing", "done"], lanes).map { id, folder in
            "  - id: \(id)\n    name: \(id)\n    folder: \"\(folder)\"\n    status: \(id)" + (id == "backlog" ? "\n    backlog: true" : "")
        }.joined(separator: "\n")
        fake.set("README.md", "---\nconfig: board\nlanes:\n\(laneYAML)\n---\n\n# Tasks\n")
        for board in 1...boards {
            let name = String(format: "Board %02d", board)
            fake.set("\(name)/README.md", "---\nconfig: project\nproject: \"\(name)\"\n---\n\n# \(name)\n")
            for (laneIndex, folder) in lanes.enumerated() {
                for card in 1...cards {
                    let id = "B\(board)-\(laneIndex)\(card)"
                    fake.set("\(name)/\(folder)/\(id).md", "---\nid: \(id)\ntitle: Card \(id)\nstatus: x\n---\n\nBody of \(id)\n")
                }
            }
        }
        return fake
    }

    /// A fresh app process: its own in-memory snapshots, the same disk caches.
    private func source(_ fake: FakeGitHub) -> GitPontFileSource {
        let registry = RepositorySnapshotRegistry(blobs: BlobCache(directory: work.appendingPathComponent("blobs")),
                                                  directory: work.appendingPathComponent("trees"))
        return GitPontFileSource(provider: GitHubProvider(httpClient: fake), instance: .github, owner: "o", repo: "r",
                                 branch: "main", token: "token", snapshots: registry)
    }

    private func waitForStoredTree() async {
        let folder = work.appendingPathComponent("trees")
        for _ in 0..<200 {
            if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path), !names.isEmpty { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func summarize(_ source: GitPontFileSource, boards: Int) async throws -> Int {
        var total = 0
        for board in 1...boards {
            total += try await RemoteBoardStore.listing(source: source, folder: String(format: "Board %02d", board)).total
        }
        return total
    }

    // MARK: Board summaries (what a launch does)

    func testSummariesOfManyBoardsCostAFewCallsAndNoneWhenNothingChanged() async throws {
        let boards = 24
        let fake = makeRepository(boards: boards, cards: 4)

        // Cold: one head, one tree, one read per distinct README (the boards' own and the root's).
        let cold = try await summarize(source(fake), boards: boards)
        XCTAssertEqual(cold, boards * 6 * 4)
        XCTAssertEqual(fake.count("contents"), 0, "no directory listing may be asked for")
        XCTAssertEqual(fake.count("head"), 1)
        XCTAssertEqual(fake.count("tree"), 1)
        XCTAssertEqual(fake.count("blob"), boards + 1)
        XCTAssertEqual(fake.total, boards + 3)
        await waitForStoredTree()

        // The next launch with the head unchanged: the head only (one call, free when the provider answers 304).
        fake.resetCounts()
        let warm = try await summarize(source(fake), boards: boards)
        XCTAssertEqual(warm, cold)
        XCTAssertEqual(fake.total, 1)
        XCTAssertEqual(fake.count("head"), 1)

        // A push that touches one card: a new head and a new tree, and no file is read again.
        fake.set("Board 03/1. To do/B3-NEW.md", "---\nid: B3-NEW\ntitle: New\n---\n")
        fake.push()
        fake.resetCounts()
        let changed = try await summarize(source(fake), boards: boards)
        XCTAssertEqual(changed, cold + 1)
        XCTAssertEqual(fake.total, 2)
        XCTAssertEqual(fake.count("blob"), 0)
    }

    func testRepeatedReadsInOneSessionShareTheHeadLookup() async throws {
        let fake = makeRepository(boards: 3, cards: 2)
        let files = source(fake)
        _ = try await summarize(files, boards: 3)
        _ = try await summarize(files, boards: 3)
        XCTAssertEqual(fake.count("head"), 1)
        XCTAssertEqual(fake.count("tree"), 1)
    }

    // MARK: Whole boards

    func testLoadingBoardsReadsEachFileOnceAndOnlyChangedFilesAfterwards() async throws {
        let boards = 20
        let fake = makeRepository(boards: boards, cards: 4)
        func loadAll(_ files: GitPontFileSource) async throws -> Int {
            var cards = 0
            for board in 1...boards {
                let loaded = try await RemoteBoardStore.loadBoard(source: files, folder: String(format: "Board %02d", board), loadBacklog: true)
                cards += loaded.board.columns.reduce(0) { $0 + $1.cards.count }
            }
            return cards
        }

        let cold = try await loadAll(source(fake))
        XCTAssertEqual(cold, boards * 6 * 4)
        XCTAssertEqual(fake.count("contents"), 0)
        XCTAssertEqual(fake.count("tree"), 1)
        // The README of each board, the root README, and each card, once.
        XCTAssertEqual(fake.count("blob"), 1 + boards + boards * 6 * 4)
        await waitForStoredTree()

        fake.resetCounts()
        let warm = try await loadAll(source(fake))
        XCTAssertEqual(warm, cold)
        XCTAssertEqual(fake.total, 1, "nothing changed: only the head is asked for")

        fake.set("Board 07/2. In Progress/B7-21.md", "---\nid: B7-21\ntitle: Edited\nstatus: x\n---\n\nChanged\n")
        fake.push()
        fake.resetCounts()
        let edited = try await loadAll(source(fake))
        XCTAssertEqual(edited, cold)
        XCTAssertEqual(fake.count("blob"), 1, "just the changed card is read")
        XCTAssertEqual(fake.count("tree"), 1)
        XCTAssertEqual(fake.total, 3)
    }

    func testALongFolderIsReadByOneFolderRequestAndKeptByContent() async throws {
        let fake = makeRepository(boards: 1, cards: 12)
        let files = source(fake)
        let cold = try await RemoteBoardStore.loadBoard(source: files, folder: "Board 01", loadBacklog: true)
        XCTAssertEqual(cold.board.columns.reduce(0) { $0 + $1.cards.count }, 6 * 12)
        // Six folders of twelve cards: a folder request each, not seventy-two file reads.
        XCTAssertEqual(fake.count("graphql"), 6)
        XCTAssertEqual(fake.count("blob"), 2, "only the two READMEs are read by id")

        fake.resetCounts()
        let again = try await RemoteBoardStore.loadBoard(source: source(fake), folder: "Board 01", loadBacklog: true)
        XCTAssertEqual(again.board.columns.reduce(0) { $0 + $1.cards.count }, 6 * 12)
        XCTAssertEqual(fake.count("graphql"), 0, "the texts were kept under their ids")
        XCTAssertEqual(fake.count("blob"), 0)
    }

    // MARK: Behaviour the app relies on

    func testAWriteMakesTheNextReadLookTheHeadUpAgain() async throws {
        let fake = makeRepository(boards: 2, cards: 2)
        let files = source(fake)
        _ = try await files.list("Board 01")
        XCTAssertEqual(fake.count("head"), 1)
        fake.set("Board 01/1. To do/B1-NEW.md", "new")
        fake.push()
        await files.snapshot?.invalidate()
        let names = try await files.list("Board 01/1. To do").map(\.name)
        XCTAssertTrue(names.contains("B1-NEW.md"))
        XCTAssertEqual(fake.count("head"), 2)
    }

    func testAMissingFolderOrFileReadsAsNotFoundWithoutAnyRequest() async throws {
        let fake = makeRepository(boards: 1, cards: 1)
        let files = source(fake)
        _ = try await files.list("")
        fake.resetCounts()
        do { _ = try await files.list("Board 01/9. Nowhere"); XCTFail("expected an error") } catch {}
        do { _ = try await files.readText("Board 01/missing.md"); XCTFail("expected an error") } catch {}
        let present = try await files.readDataIfPresent("Board 01/missing.md")
        XCTAssertNil(present)
        XCTAssertEqual(fake.total, 0)
    }

    func testARepositoryTooLargeForOneTreeIsReadFolderByFolder() async throws {
        let fake = makeRepository(boards: 2, cards: 1)
        fake.treeIsTruncated = true
        let files = source(fake)
        // Reading through the snapshot declines; the folder-by-folder path (GitHub contents) is used instead.
        _ = try? await files.list("Board 01")
        XCTAssertEqual(fake.count("tree"), 1)
        XCTAssertEqual(fake.count("contents"), 1)
        _ = try? await files.list("Board 02")
        XCTAssertEqual(fake.count("tree"), 1, "the verdict is kept for this head")
    }

    func testUnsentLocalWritesStillShowOverTheSnapshot() async throws {
        let fake = makeRepository(boards: 1, cards: 1)
        let base = source(fake)
        let outbox = Outbox(directory: work.appendingPathComponent("outbox"))
        let wrapped = OutboxSource(base: base, outbox: outbox, repoKey: "o/r", branch: "main",
                                   cache: ReadCache(directory: work.appendingPathComponent("read")), saved: {})
        try await wrapped.write(path: "Board 01/1. To do/B1-LOCAL.md", text: "local", message: "m")
        try await wrapped.write(path: "Board 01/README.md", text: "edited readme", message: "m")

        let names = try await wrapped.list("Board 01/1. To do").map(\.name)
        XCTAssertTrue(names.contains("B1-LOCAL.md"))
        XCTAssertTrue(names.contains("B1-11.md"))
        let local = try await wrapped.readText("Board 01/1. To do/B1-LOCAL.md")
        XCTAssertEqual(local, "local")
        let readme = try await wrapped.readText("Board 01/README.md")
        XCTAssertEqual(readme, "edited readme")
        let untouched = try await wrapped.readText("Board 01/1. To do/B1-11.md")
        XCTAssertTrue(untouched.contains("Body of B1-11"))
    }
}

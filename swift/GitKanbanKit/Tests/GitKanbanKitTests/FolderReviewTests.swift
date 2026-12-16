import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// Folder sources (no git) and review actions, end-to-end over a real temp folder laid out
/// like `~/Projects`: a `Tasks/` board whose root config sets `review_path`, and the
/// project's review requests in `<Project>/review/`.
@MainActor
final class FolderReviewTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gk-folder-\(UUID().uuidString)", isDirectory: true)
        try write("Tasks/README.md", """
        ---
        config: board
        review_path: "../../{folder}/review"
        lanes:
          - id: todo
            name: To do
            folder: "1. To do"
            status: todo
          - id: done
            name: Done
            folder: "5. Done"
            status: done
            terminal: true
        users:
          - id: sil
            github: \(NSUserName())
        ---
        """)
        try write("Tasks/Morrow/README.md", "---\nconfig: project\nproject: Morrow\nlanes: []\n---\n")
        try write("Tasks/Morrow/1. To do/MORROW-1.md", CardText.make(
            id: "MORROW-1", title: "Pets", project: "Morrow", status: "todo",
            priority: nil, type: nil, assignee: nil, order: "1", body: "# Pets"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Tasks/Morrow/5. Done"), withIntermediateDirectories: true)
        try write("Morrow/review/MORROW-1-dogs/review.md", """
        ---
        config: review
        id: MORROW-1-dogs
        card: MORROW-1
        title: Dogs
        agent_only: keep
        items:
          - id: dog-v1
            file: dog-v1.png
            status: pending
            comments: []
        ---
        """)
        try write("Morrow/review/MORROW-1-dogs/dog-v1.png", "png-bytes")
        try write("Morrow/review/.hidden/review.md", "---\nitems: []\n---\n")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func entry() -> AddedRepo {
        AddedRepo(namespace: "folder", name: "Projects", branch: "", isPrivate: true,
                  boards: [SelectedBoard(folder: "Tasks/Morrow", name: "Morrow")],
                  kind: .localFolder(path: root.path, bookmark: nil))
    }

    func testLocalSourceListsAndRejectsUnsafePaths() async throws {
        let source = LocalFolderSource(root: root, securityScoped: false)
        let names = try await source.list("Morrow/review").map(\.name)
        XCTAssertEqual(names, ["MORROW-1-dogs"])
        for bad in ["../x", "/etc/passwd", "Tasks/.git/config", "a\\b"] {
            do { _ = try await source.readText(bad); XCTFail("read \(bad)") } catch {}
        }
    }

    func testVersionedWriteDetectsConflicts() async throws {
        let source = LocalFolderSource(root: root, securityScoped: false)
        let (text, version) = try await source.readVersioned("Tasks/README.md")
        try await Task.sleep(nanoseconds: 20_000_000)
        try write("Tasks/README.md", text + "\nagent edit\n")
        do {
            try await source.write(path: "Tasks/README.md", text: "mine", ifVersion: version)
            XCTFail("expected conflict")
        } catch is SourceConflictError {}
        XCTAssertTrue(try read("Tasks/README.md").hasSuffix("agent edit\n"))
        try await source.write(path: "new/file.md", text: "x", ifVersion: nil)
        XCTAssertEqual(try read("new/file.md"), "x")
    }

    func testBoardOpensOverAFolderAndLoadsItsReviews() async throws {
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.board?.columns.first?.cards.map(\.fields.id), ["MORROW-1"])
        XCTAssertEqual(model.reviewFolder, "Morrow/review")
        XCTAssertEqual(model.reviews.map(\.id), ["MORROW-1-dogs"])
        XCTAssertEqual(model.pendingReviewCount, 1)
        XCTAssertEqual(model.reviews(for: model.board!.columns[0].cards[0]).count, 1)
        XCTAssertEqual(model.reviewerID, "sil")
        let request = model.reviews[0]
        let local = await model.localAssetURL(request, file: "dog-v1.png")
        XCTAssertEqual(local?.standardizedFileURL.path, root.appendingPathComponent("Morrow/review/MORROW-1-dogs/dog-v1.png").standardizedFileURL.path)
        model.closeRepo()
    }

    func testAnHTMLItemLoadsFromTheRequestFolderAndNothingWider() async throws {
        try write("Morrow/review/MORROW-1-dogs/listen.html", "<html><audio src=\"take.m4a\"></audio></html>")
        try write("Morrow/review/MORROW-1-dogs/take.m4a", "audio")
        try write("Morrow/review/MORROW-1-dogs/pointer.html", "gitkittie-media 1\nsha256 abc\n")
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        let request = model.reviews[0]
        let page = await model.webPage(request, file: "listen.html")
        let folder = root.appendingPathComponent("Morrow/review/MORROW-1-dogs").standardizedFileURL
        XCTAssertEqual(page?.page.standardizedFileURL.path, folder.appendingPathComponent("listen.html").path)
        XCTAssertEqual(page?.root.standardizedFileURL.path, folder.path)
        XCTAssertTrue(ReviewWebPolicy.contains(folder.appendingPathComponent("take.m4a"), in: page!.root))
        XCTAssertFalse(ReviewWebPolicy.contains(root.appendingPathComponent("Tasks/README.md"), in: page!.root))
        let escaped = await model.webPage(request, file: "../../../Tasks/README.md")
        XCTAssertNil(escaped, "a page outside the request folder is not loaded")
        let unresolved = await model.webPage(request, file: "pointer.html")
        XCTAssertNil(unresolved, "a media pointer the source could not resolve is not rendered as a page")
        model.closeRepo()
    }

    func testDecideAndCommentWriteOnlyReviewerFields() async throws {
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        let request = model.reviews[0]
        await model.decide(request, item: request.items[0], status: .approved)
        await model.comment(model.reviews[0], item: model.reviews[0].items[0], text: "Lovely")
        XCTAssertNil(model.errorMessage)
        let item = model.reviews[0].items[0]
        XCTAssertEqual(item.status, .approved)
        XCTAssertEqual(item.decidedBy, "sil")
        XCTAssertEqual(item.comments.map(\.text), ["Lovely"])
        let onDisk = try read("Morrow/review/MORROW-1-dogs/review.md")
        XCTAssertTrue(onDisk.contains("agent_only: keep"))
        XCTAssertEqual(Review.parse(onDisk, folder: "f").items[0].status, .approved)
        model.closeRepo()
    }

    func testLastDecisionCompletesInboxWhileKeepingReviewHistory() async throws {
        let model = AppModel()
        let repo = entry()
        model.addedRepos = [repo]
        await model.loadReviewInbox()
        XCTAssertEqual(model.pendingReviewTotal, 1)
        let request = try XCTUnwrap(model.openReviewRequests.first)
        let item = try XCTUnwrap(request.items.first)

        await model.comment(request, item: item, text: "Looks promising.")
        XCTAssertEqual(model.reviewInboxCompletion, 0)
        await model.decide(request, item: item, status: .approved)

        XCTAssertEqual(model.pendingReviewTotal, 0)
        XCTAssertEqual(model.reviewInboxCompletion, 1)
        XCTAssertEqual(model.reviewRequest(request.ref)?.items.first?.status, .approved)
    }

    func testImageMarkupCanBeTheOnlyExplanationForChanges() async throws {
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        let request = try XCTUnwrap(model.reviews.first)
        let item = try XCTUnwrap(request.items.first)
        let refused = await model.decide(request, item: item, status: .changesRequested)
        XCTAssertFalse(refused)

        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR9sAAAAASUVORK5CYII="))
        let sent = await model.decide(request, item: item, status: .changesRequested,
                                      markup: ReviewMarkupAttachment(png: png))
        XCTAssertTrue(sent, model.errorMessage ?? "")
        let updated = try XCTUnwrap(model.reviews.first?.items.first)
        let comment = try XCTUnwrap(updated.comments.last)
        let file = try XCTUnwrap(comment.image)
        XCTAssertEqual(updated.status, .changesRequested)
        XCTAssertEqual(comment.text, "See the marked-up image.")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Morrow/review/MORROW-1-dogs/" + file)), png)
        XCTAssertTrue(try read("Morrow/review/MORROW-1-dogs/review.md").contains("agent_only: keep"))
        model.closeRepo()
    }

    func testAWholeRequestIsAnsweredCommentedLinkedAndRemoved() async throws {
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        let request = model.reviews[0]
        let waiting = request.items.filter { $0.status == .pending }.count
        XCTAssertGreaterThan(waiting, 0)

        await model.commentAll(request, text: "Second pass please")
        await model.decideAll(model.reviews[0], status: .rejected)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.reviews[0].items.filter { $0.status == .rejected }.count, waiting)
        XCTAssertTrue(model.reviews[0].items.allSatisfy { $0.comments.last?.text == "Second pass please" })
        XCTAssertTrue(try read("Morrow/review/MORROW-1-dogs/review.md").contains("agent_only: keep"))

        let file = model.reviews[0].items[0].file
        XCTAssertEqual(model.reviewPath(model.reviews[0], file: file), "Morrow/review/MORROW-1-dogs/\(file)")
        XCTAssertEqual(model.reviewLink(model.reviews[0], file: file)?.isFileURL, true)

        await model.removeReview(model.reviews[0])
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.reviews.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Morrow/review/MORROW-1-dogs/review.md").path))
        model.closeRepo()
    }

    func testMarkReadWritesOnlyReadFieldsAndIndexesAttachments() async throws {
        try write("Tasks/Morrow/5. Done/MORROW-2.md", """
        ---
        id: MORROW-2
        title: Shipped
        project: Morrow
        status: done
        updated_at: 2026-11-08T10:00:00Z
        agent_field: keep
        ---
        # Shipped

        ## Activity log

        - 2026-11-08T10:00:00Z — `claude` moved it to Done
        """)
        try write("Tasks/Morrow/attachments/MORROW-2/after.png", "png")
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        await model.loadAttachmentIndex()
        XCTAssertEqual(model.attachmentCardIDs, ["MORROW-2"])

        let done = try XCTUnwrap(BoardProgress.groups(model.board!.columns).first { $0.stage == .checkedOff })
        let card = try XCTUnwrap(done.entries.first?.card)
        XCTAssertTrue(BoardProgress.isUnread(card.fields))
        XCTAssertEqual(BoardProgress.latestActivity(card.body), "2026-11-08T10:00:00Z — `claude` moved it to Done")

        await model.markRead([card])
        XCTAssertNil(model.errorMessage)
        let reloaded = try XCTUnwrap(model.board?.columns.last?.cards.first)
        XCTAssertFalse(BoardProgress.isUnread(reloaded.fields))
        XCTAssertEqual(reloaded.fields.readBy, "sil")
        let onDisk = try read("Tasks/Morrow/5. Done/MORROW-2.md")
        XCTAssertTrue(onDisk.contains("agent_field: keep"))
        XCTAssertTrue(onDisk.contains("updated_at: 2026-11-08T10:00:00Z"))

        // An agent update after reading makes it unread again.
        try write("Tasks/Morrow/5. Done/MORROW-2.md", onDisk.replacingOccurrences(of: "updated_at: 2026-11-08T10:00:00Z", with: "updated_at: 2099-01-01T00:00:00Z"))
        await model.selectProject(model.selectedProject!)
        XCTAssertTrue(BoardProgress.isUnread(try XCTUnwrap(model.board?.columns.last?.cards.first).fields))
        model.closeRepo()
    }

    func testBoardWithoutReviewFolderShowsNoReviews() async throws {
        try write("Tasks/README.md", try read("Tasks/README.md").replacingOccurrences(of: "review_path: \"../../{folder}/review\"\n", with: ""))
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        // Nothing is configured: the board's own `review/` folder is where they would be.
        XCTAssertEqual(model.reviewFolder, "Tasks/Morrow/review")
        XCTAssertTrue(model.reviews.isEmpty)
        model.closeRepo()
    }

    /// Reviews kept inside the board (`<board>/review/`) are found without any setting,
    /// and their request files are not mistaken for cards.
    func testReviewsInsideTheBoardAreFoundByDefault() async throws {
        try write("Tasks/README.md", try read("Tasks/README.md").replacingOccurrences(of: "review_path: \"../../{folder}/review\"\n", with: ""))
        try write("Tasks/Morrow/review/MORROW-1-cats/review.md", "---\nid: MORROW-1-cats\ncard: MORROW-1\ntitle: Cats\nitems:\n  - id: cat-v1\n    file: cat-v1.png\n    status: pending\n    comments: []\n---\n")
        let model = AppModel()
        await model.openBoard(entry(), folder: "Tasks/Morrow")
        XCTAssertEqual(model.reviews.map(\.id), ["MORROW-1-cats"])
        XCTAssertEqual(model.board?.uncategorised.count, 0)
        model.closeRepo()
    }

    /// A request is announced once: what was open at the last look is not news, and the
    /// very first look announces nothing.
    func testOnlyRequestsThatNewlyNeedAnAnswerAreAnnounced() {
        XCTAssertEqual(AppModel.newlyOpen(["a", "b"], known: nil), [], "the first look is the starting point")
        XCTAssertEqual(AppModel.newlyOpen(["a", "b", "c"], known: ["a", "b"]), ["c"])
        XCTAssertEqual(AppModel.newlyOpen(["a"], known: ["a", "b"]), [])
        XCTAssertEqual(AppModel.newlyOpen(["a", "b"], known: []), ["a", "b"], "after an empty look everything open is new")
    }

    /// The inbox gathers every added board's requests without a board being open, and a
    /// decision made from it is written to the right folder.
    func testInboxGathersAllBoardsAndDecidesWithoutAnOpenBoard() async throws {
        // A second board, in another folder source, that keeps its reviews inside itself.
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("gk-folder-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: other) }
        func writeOther(_ path: String, _ text: String) throws {
            let url = other.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try writeOther("Arvik/README.md", "---\nconfig: board\nproject: Arvik\nlanes:\n  - id: todo\n    name: To do\n    folder: \"1. To do\"\n    status: todo\n---\n")
        try writeOther("Arvik/review/ARVIK-5-clips/review.md", "---\nid: ARVIK-5-clips\ntitle: Clips\nitems:\n  - id: a\n    file: a.png\n    status: pending\n    comments: []\n  - id: b\n    file: b.png\n    status: approved\n    comments: []\n---\n")
        try writeOther("Arvik/review/ARVIK-6-done/review.md", "---\nid: ARVIK-6-done\ntitle: Done\nitems:\n  - id: a\n    file: a.png\n    status: approved\n    comments: []\n---\n")
        let second = AddedRepo(namespace: "folder", name: "Other", branch: "", isPrivate: true,
                               boards: [SelectedBoard(folder: "Arvik", name: "Arvik"), SelectedBoard(folder: "Empty", name: "Empty")],
                               kind: .localFolder(path: other.path, bookmark: nil))

        let model = AppModel()
        model.addedRepos = [entry(), second]
        await model.loadReviewInbox()
        XCTAssertNil(model.board, "the inbox opens no board")
        XCTAssertEqual(model.reviewInbox.map(\.boardName), ["Morrow", "Arvik"], "a board without requests is left out")
        XCTAssertEqual(model.pendingReviewTotal, 2)
        XCTAssertEqual(model.openReviewRequests.map(\.id), ["MORROW-1-dogs", "ARVIK-5-clips"])
        XCTAssertTrue(model.hasReviews)

        let clips = try XCTUnwrap(model.reviewInbox[1].requests.first { $0.id == "ARVIK-5-clips" })
        XCTAssertEqual(clips.origin, second.id)
        await model.decide(clips, item: clips.items[0], status: .rejected)
        XCTAssertNil(model.errorMessage)
        let onDisk = try String(contentsOf: other.appendingPathComponent("Arvik/review/ARVIK-5-clips/review.md"), encoding: .utf8)
        XCTAssertEqual(Review.parse(onDisk, folder: "f").items[0].status, .rejected)
        XCTAssertEqual(model.reviewRequest(clips.ref)?.items[0].status, .rejected, "the inbox shows the decision")
        XCTAssertEqual(model.pendingReviewTotal, 1)
        XCTAssertEqual(model.openReviewRequests.map(\.id), ["MORROW-1-dogs"])
        // The first source's file was not touched.
        XCTAssertEqual(Review.parse(try read("Morrow/review/MORROW-1-dogs/review.md"), folder: "f").items[0].status, .pending)
        let data = await model.assetData(model.reviewInbox[0].requests[0], file: "dog-v1.png")
        XCTAssertEqual(data, Data("png-bytes".utf8))
    }

    func testSavedProviderReposStillDecode() throws {
        let legacy = #"[{"namespace":"sil","name":"repo","branch":"main","isPrivate":false,"boards":[]}]"#
        let decoded = try JSONDecoder().decode([AddedRepo].self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.first?.kind, .provider)
        XCTAssertEqual(decoded.first?.fullName, "sil/repo")
    }

    func testServerSourceEncodesPathsForHono() {
        let source = ServerFolderSource(baseURL: URL(string: "https://mac.ts.net")!)
        XCTAssertEqual(source.endpoint("file", path: "Tasks/1. To do/a+b.md").absoluteString,
                       "https://mac.ts.net/api/file?path=Tasks/1.%20To%20do/a%2Bb.md")
    }
}

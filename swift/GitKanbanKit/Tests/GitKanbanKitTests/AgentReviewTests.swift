import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// The review tools an agent gets, end-to-end over a real temp folder: ask for a review,
/// see the reviewer's decisions, record them as handled, and have the finished request
/// cleared away.
@MainActor
final class AgentReviewTests: XCTestCase {
    private var root: URL!
    private var board: AgentBoard!

    private actor CountingFolderSource: VersionedBoardSource, BatchWritable {
        private let base: LocalFolderSource
        private let root: URL
        private(set) var writes = 0

        init(root: URL) { self.root = root; base = LocalFolderSource(root: root, securityScoped: false) }
        func list(_ directory: String) async throws -> [BoardFileEntry] { try await base.list(directory) }
        func readText(_ path: String) async throws -> String { try await base.readText(path) }
        func readData(_ path: String) async throws -> Data { try await base.readData(path) }
        func readVersioned(_ path: String) async throws -> (text: String, version: String?) { try await base.readVersioned(path) }
        func write(path: String, text: String, ifVersion version: String?) async throws {
            try await base.write(path: path, text: text, ifVersion: version)
            writes += 1
            try Self.commit(path, message: "Review update", root: root)
        }
        func write(path: String, text: String, message: String) async throws {
            try await base.write(path: path, text: text, message: message)
            writes += 1
            try Self.commit(path, message: message, root: root)
        }
        func writeData(path: String, data: Data, message: String) async throws {
            try await base.writeData(path: path, data: data, message: message)
            writes += 1
            try Self.commit(path, message: message, root: root)
        }
        func writeTexts(_ texts: [String: String], message: String) async throws -> Bool {
            try await writeFiles(texts.mapValues { Data($0.utf8) }, message: message)
        }
        func writeFiles(_ files: [String: Data], message: String) async throws -> Bool {
            for (path, data) in files { try await base.writeData(path: path, data: data, message: message) }
            writes += 1
            try Self.runGit(["add", "--"] + files.keys.sorted(), root: root)
            try Self.runGit(["commit", "-m", message], root: root)
            return true
        }
        func deleteFiles(_ paths: [String], message: String) async throws -> Bool {
            for path in paths { try await base.delete(path: path, message: message) }
            writes += 1
            try Self.runGit(["add", "-A", "--"] + paths, root: root)
            try Self.runGit(["commit", "-m", message], root: root)
            return true
        }
        func delete(path: String, message: String) async throws {
            try await base.delete(path: path, message: message)
            try Self.commit(path, message: message, root: root)
        }

        private static func commit(_ path: String, message: String, root: URL) throws {
            try runGit(["add", "--", path], root: root)
            try runGit(["commit", "-m", message], root: root)
        }

        @discardableResult
        private static func runGit(_ arguments: [String], root: URL) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "-C", root.path] + arguments
            let errors = Pipe()
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "AgentReviewTests", code: Int(process.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)])
            }
            return ""
        }
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gk-agent-review-\(UUID().uuidString)", isDirectory: true)
        try write("README.md", "---\nconfig: board\nreview_path: \"review\"\nlanes:\n  - id: todo\n    name: To do\n    folder: \"1. To do\"\n    status: todo\n---\n")
        try write("Pets/README.md", "---\nconfig: project\nproject: Pets\nlanes: []\n---\n")
        try write("Pets/1. To do/PETS-001-dogs.md", CardText.make(id: "PETS-001", title: "Dogs", project: "Pets", status: "todo"))
        board = AgentBoard(source: LocalFolderSource(root: root, securityScoped: false), folder: "Pets")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }

    @discardableResult
    private func runGit(_ arguments: [String], at directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory.path] + arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "AgentReviewTests", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: stderr.isEmpty ? stdout : stderr])
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func upload(_ id: String, revises: String? = nil) -> AgentBoard.ReviewUpload {
        AgentBoard.ReviewUpload(item: Review.NewItem(id: id, file: "\(id).png", note: "A \(id)", revises: revises), data: Data("png-\(id)".utf8))
    }

    func testImageComparisonStoresBothFilesWithOneDecision() async throws {
        let baseline = Data("before bytes".utf8)
        let revision = Data("after bytes".utf8)
        let item = Review.NewItem(id: "header", file: "header-v2.png", before: "header-v1.png")
        let result = try await board.createReview(request: nil, card: nil, title: "Header",
                                                  question: nil, notes: nil,
                                                  uploads: [.init(item: item, data: revision, before: baseline)],
                                                  agent: "codex")
        let folder = try XCTUnwrap(result["folder"] as? String)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(folder + "/header-v1.png")), baseline)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(folder + "/header-v2.png")), revision)
        let pending = try await board.listReviews(state: "pending", card: nil)
        let items = try XCTUnwrap(pending.first?["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?["before"] as? String, "header-v1.png")
        XCTAssertEqual(items.first?["file"] as? String, "header-v2.png")
    }

    func testNotifyLevelIsWrittenAndCanBeChangedLater() async throws {
        let made = try await board.createReview(request: nil, card: nil, title: "Blocked", question: nil, notes: nil,
                                                uploads: [upload("a")], notify: .urgent, agent: "claude")
        XCTAssertEqual(made["notify"] as? String, "urgent")
        let file = "Pets/review/blocked/review.md"
        var text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        XCTAssertEqual(Review.parse(text, folder: "Pets/review/blocked").notify, .urgent)
        let listed = try await board.listReviews(state: "pending", card: nil)
        XCTAssertEqual(listed.first?["notify"] as? String, "urgent")

        // Only the level, on an existing request.
        _ = try await board.createReview(request: "blocked", card: nil, title: nil, question: nil, notes: nil,
                                         uploads: [], notify: .silent, agent: "claude")
        text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        XCTAssertEqual(Review.parse(text, folder: "Pets/review/blocked").notify, .silent)
        XCTAssertEqual(Review.parse(text, folder: "Pets/review/blocked").items.map(\.id), ["a"])
    }

    func testRequestDecideHandleAndAutomaticCleanup() async throws {
        let made = try await board.createReview(request: nil, card: "PETS-001", title: "Dog models", question: "Which dog?",
                                                notes: "First pass.", uploads: [upload("dog-v1"), upload("dog-v2")], agent: "claude")
        XCTAssertEqual(made["request"] as? String, "PETS-001-dog-models")
        XCTAssertTrue(exists("Pets/review/PETS-001-dog-models/dog-v1.png"))

        // Nothing is decided yet: nothing to handle, two items pending.
        var toHandle = try await board.listReviews(state: nil, card: nil)
        XCTAssertTrue(toHandle.isEmpty)
        let pending = try await board.listReviews(state: "pending", card: "PETS-001")
        XCTAssertEqual(pending.first?["pending"] as? Int, 2)
        do {
            _ = try await board.handleReviewItem(request: "PETS-001-dog-models", item: "dog-v1", shippedTo: nil, keep: false)
            XCTFail("an undecided item cannot be handled")
        } catch is AgentBoardError {}

        // The reviewer decides, as the app does.
        let file = "Pets/review/PETS-001-dog-models/review.md"
        var text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        text = try Review.applyDecision(text, itemID: "dog-v1", status: .approved, by: "sil")
        text = try Review.applyDecision(text, itemID: "dog-v2", status: .changesRequested, by: "sil")
        text = try Review.appendComment(text, itemID: "dog-v2", by: "sil", body: "Longer ears")
        try write(file, text)

        toHandle = try await board.waitForReviews(card: nil, timeout: 5, interval: 1)
        let items = try XCTUnwrap(toHandle.first?["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["id"] as? String }, ["dog-v1", "dog-v2"])
        XCTAssertEqual(((items[1]["comments"] as? [[String: Any]])?.first?["text"]) as? String, "Longer ears")

        // A request with decisions waiting cannot be closed by accident.
        do { _ = try await board.closeReview(request: "PETS-001-dog-models", force: false); XCTFail("not finished") } catch is AgentBoardError {}

        // The redo joins the same request; the old item is handled.
        _ = try await board.createReview(request: "PETS-001-dog-models", card: nil, title: nil, question: nil, notes: nil,
                                         uploads: [upload("dog-v3", revises: "dog-v2")], agent: "claude")
        var result = try await board.handleReviewItem(request: "PETS-001-dog-models", item: "dog-v2", shippedTo: nil, keep: false)
        XCTAssertEqual(result["pending"] as? Int, 1)
        XCTAssertNil(result["closed"], "the redo is still waiting, so the request stays")
        result = try await board.handleReviewItem(request: "PETS-001-dog-models", item: "dog-v1", shippedTo: "content/dog.png", keep: false)
        XCTAssertNil(result["closed"])
        let parsed = Review.parse(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8), folder: "f")
        XCTAssertEqual(parsed.items.first { $0.id == "dog-v1" }?.shippedTo, "content/dog.png")
        XCTAssertEqual(parsed.items.first { $0.id == "dog-v1" }?.decidedBy, "sil", "the reviewer's fields are untouched")
        XCTAssertEqual(parsed.items.first { $0.id == "dog-v3" }?.revises, "dog-v2")

        // The redo is approved and handled: nothing is left, so the request is cleared away.
        try write(file, try Review.applyDecision(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8), itemID: "dog-v3", status: .approved, by: "sil"))
        result = try await board.handleReviewItem(request: "PETS-001-dog-models", item: "dog-v3", shippedTo: "content/dog.png", keep: false)
        XCTAssertEqual(result["closed"] as? Int, 4, "three assets and the request file")
        XCTAssertFalse(exists("Pets/review/PETS-001-dog-models/review.md"))
        XCTAssertFalse(exists("Pets/review/PETS-001-dog-models/dog-v1.png"))
        let all = try await board.listReviews(state: "all", card: nil)
        XCTAssertTrue(all.isEmpty)
    }

    func testACommentOnTheWholeRequestReachesTheAgentUntilHandled() async throws {
        _ = try await board.createReview(request: nil, card: "PETS-001", title: "Dog models", question: nil,
                                         notes: nil, uploads: [upload("dog-v1"), upload("dog-v2")], agent: "claude")
        let file = "Pets/review/PETS-001-dog-models/review.md"
        var text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        text = try Review.appendRequestComment(text, by: "sil", body: "All of these need a darker outline")
        try write(file, text)

        // Written once, on the request; no file got a copy.
        let parsed = Review.parse(text, folder: "f")
        XCTAssertEqual(parsed.comments.map(\.text), ["All of these need a darker outline"])
        XCTAssertTrue(parsed.items.allSatisfy { $0.comments.isEmpty })

        // Nothing is decided, yet the comment is something to act on.
        var toHandle = try await board.listReviews(state: nil, card: nil)
        XCTAssertEqual(toHandle.count, 1)
        XCTAssertEqual(toHandle.first?["comments_to_handle"] as? Bool, true)
        XCTAssertEqual(((toHandle.first?["comments"] as? [[String: Any]])?.first?["text"]) as? String, "All of these need a darker outline")
        XCTAssertEqual((toHandle.first?["items"] as? [[String: Any]])?.count, 0)

        let result = try await board.handleReviewItem(request: "PETS-001-dog-models", item: "comments", shippedTo: nil, keep: false)
        XCTAssertEqual(result["pending"] as? Int, 2)
        XCTAssertNil(result["closed"], "the files still wait for the reviewer")
        toHandle = try await board.listReviews(state: nil, card: nil)
        XCTAssertTrue(toHandle.isEmpty)
        let all = try await board.listReviews(state: "all", card: nil)
        XCTAssertEqual(all.first?["comments_to_handle"] as? Bool, false)

        // A newer comment is to handle again.
        text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        text = try Review.appendRequestComment(text, by: "sil", body: "And a bit smaller", at: Date().addingTimeInterval(5))
        try write(file, text)
        toHandle = try await board.listReviews(state: nil, card: nil)
        XCTAssertEqual(toHandle.first?["comments_to_handle"] as? Bool, true)
    }

    func testBatchHandlingWritesReviewOnceAndValidatesBeforeChangingIt() async throws {
        try runGit(["init", "-b", "main"], at: root)
        try runGit(["config", "user.name", "Agent Review Test"], at: root)
        try runGit(["config", "user.email", "agent-review@example.test"], at: root)
        try runGit(["add", "."], at: root)
        try runGit(["commit", "-m", "Seed review board"], at: root)
        let source = CountingFolderSource(root: root)
        let batchBoard = AgentBoard(source: source, folder: "Pets")
        let itemIDs = (1...38).map { "item-\($0)" }
        let commitsBeforeCreate = Int(try runGit(["rev-list", "--count", "HEAD"], at: root))!
        _ = try await batchBoard.createReview(request: nil, card: nil, title: "Batch", question: nil, notes: nil,
                                              uploads: itemIDs.map { upload($0) }, agent: "claude")
        XCTAssertEqual(Int(try runGit(["rev-list", "--count", "HEAD"], at: root))!, commitsBeforeCreate + 1,
                       "review files and the request land in one real git commit")
        let path = "Pets/review/batch/review.md"
        var text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        for itemID in itemIDs {
            text = try Review.applyDecision(text, itemID: itemID, status: .approved, by: "sil")
        }
        try write(path, text)
        let writesBeforeBatch = await source.writes
        let commitsBeforeBatch = Int(try runGit(["rev-list", "--count", "HEAD"], at: root))!

        do {
            _ = try await batchBoard.handleReviewItems(request: "batch", items: [itemIDs[0], "missing"], keep: true)
            XCTFail("an invalid id must reject the complete batch")
        } catch is AgentBoardError {}
        let writesAfterRejectedBatch = await source.writes
        XCTAssertEqual(writesAfterRejectedBatch, writesBeforeBatch, "validation must happen before writing")

        let result = try await batchBoard.handleReviewItems(request: "batch", items: itemIDs, keep: true)
        XCTAssertEqual(result["items"] as? [String], itemIDs)
        let writesAfterBatch = await source.writes
        XCTAssertEqual(writesAfterBatch, writesBeforeBatch + 1, "all review edits share one source write/commit")
        XCTAssertEqual(Int(try runGit(["rev-list", "--count", "HEAD"], at: root))!, commitsBeforeBatch + 1,
                       "all review entries land in one real git commit")
        let handled = Review.parse(try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8), folder: "f")
        XCTAssertTrue(handled.items.allSatisfy { $0.handledAt != nil })
    }

    func testFinishingABatchRemovesTheReviewInOneRealGitCommit() async throws {
        try runGit(["init", "-b", "main"], at: root)
        try runGit(["config", "user.name", "Agent Review Test"], at: root)
        try runGit(["config", "user.email", "agent-review@example.test"], at: root)
        try runGit(["add", "."], at: root)
        try runGit(["commit", "-m", "Seed review board"], at: root)
        let source = CountingFolderSource(root: root)
        let batchBoard = AgentBoard(source: source, folder: "Pets")
        _ = try await batchBoard.createReview(request: nil, card: nil, title: "Close batch", question: nil, notes: nil,
                                              uploads: [upload("first"), upload("second")], agent: "claude")
        let path = "Pets/review/close-batch/review.md"
        var text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        text = try Review.applyDecision(text, itemID: "first", status: .approved, by: "sil")
        text = try Review.applyDecision(text, itemID: "second", status: .approved, by: "sil")
        try write(path, text)
        let commitsBeforeBatch = Int(try runGit(["rev-list", "--count", "HEAD"], at: root))!

        let result = try await batchBoard.handleReviewItems(request: "close-batch", items: ["first", "second"], keep: false)

        XCTAssertEqual(result["closed"] as? Int, 3)
        XCTAssertEqual(Int(try runGit(["rev-list", "--count", "HEAD"], at: root))!, commitsBeforeBatch + 1)
        XCTAssertFalse(exists("Pets/review/close-batch/review.md"))
    }

    func testAnAcknowledgedItemIsSeenByTheAgentAndHandledWithoutShipping() async throws {
        _ = try await board.createReview(request: nil, card: nil, title: "Notes", question: nil, notes: nil,
                                         uploads: [upload("a"), upload("b")], agent: "claude")
        let file = "Pets/review/notes/review.md"
        var text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        text = try Review.applyDecision(text, itemID: "a", status: .acknowledged, by: "sil")
        try write(file, text)

        let listed = try await board.listReviews(state: nil, card: nil)
        let items = try XCTUnwrap(listed.first?["items"] as? [[String: Any]])
        let a = try XCTUnwrap(items.first { $0["id"] as? String == "a" })
        XCTAssertEqual(a["status"] as? String, "acknowledged")
        XCTAssertEqual(a["to_handle"] as? Bool, true)
        XCTAssertEqual(listed.first?["to_handle"] as? Int, 1)
        XCTAssertEqual(listed.first?["pending"] as? Int, 1, "b still waits")
        XCTAssertEqual(items.count, 1, "only what was decided is listed to handle")

        // Handled like any decision, nothing shipped; the request finishes once the rest is decided.
        var result = try await board.handleReviewItem(request: "notes", item: "a", shippedTo: nil, keep: false)
        XCTAssertNil(result["closed"])
        text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        XCTAssertEqual(Review.parse(text, folder: "f").items.first?.status, .acknowledged)
        try write(file, try Review.applyDecision(text, itemID: "b", status: .acknowledged, by: "sil"))
        let outcome = try await board.listReviews(state: "all", card: nil)
        XCTAssertTrue((outcome.first?["outcome"] is NSNull), "all acknowledged: no outcome, so no actions")
        result = try await board.handleReviewItem(request: "notes", item: "b", shippedTo: nil, keep: false)
        XCTAssertNotNil(result["closed"])
    }

    func testWaitReturnsEmptyWhenNothingIsDecidedAndKeepLeavesAFinishedRequest() async throws {
        _ = try await board.createReview(request: nil, card: nil, title: "Icons", question: nil, notes: nil, uploads: [upload("a")], agent: "claude")
        let waited = try await board.waitForReviews(card: nil, timeout: 1, interval: 1)
        XCTAssertTrue(waited.isEmpty)
        let file = "Pets/review/icons/review.md"
        try write(file, try Review.applyDecision(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8), itemID: "a", status: .rejected, by: "sil"))
        let result = try await board.handleReviewItem(request: "icons", item: "a", shippedTo: nil, keep: true)
        XCTAssertEqual(result["finished"] as? Bool, true)
        XCTAssertTrue(exists(file))
        let closed = try await board.closeReview(request: "icons", force: false)
        XCTAssertEqual(closed["closed"] as? Int, 2)
        XCTAssertFalse(exists(file))
        // A request for a card that does not exist is refused before anything is written.
        do {
            _ = try await board.createReview(request: nil, card: "PETS-999", title: "X", question: nil, notes: nil, uploads: [upload("b")], agent: "claude")
            XCTFail("unknown card")
        } catch is AgentBoardError {}
        XCTAssertFalse(exists("Pets/review/PETS-999-x"))
    }

    private func providers(id: String = "providers") -> Review.NewQuestion {
        Review.NewQuestion(id: id, question: "Which providers at first release?", detail: "Gmail needs **verification**.",
                           select: .one, allowsOther: true,
                           options: [ReviewQuestionOption(id: "icloud", label: "iCloud only", detail: "Smallest scope."),
                                     ReviewQuestionOption(id: "imap", label: "iCloud and IMAP")])
    }

    func testQuestionPicturesAreWrittenAndReferenced() async throws {
        let png = Data("png-bytes".utf8)
        let raw: [String: Any] = [
            "id": "l", "question": "Which l?", "image_file_name": "specimen.png", "image_base64": png.base64EncodedString(),
            "image_alt": "The word hello",
            "options": [
                ["id": "tailed", "label": "Tailed", "image_file_name": "l-tailed.png", "image_base64": png.base64EncodedString(), "image_alt": "A tailed l"],
                ["id": "plain", "label": "Plain", "image": "specimen.png"],
            ],
        ]
        let parsed = try AppModel.agentQuestionWithImages(raw)
        XCTAssertEqual(parsed.images.map(\.file), ["specimen.png", "l-tailed.png"])
        XCTAssertEqual(parsed.question.options[1].image, "specimen.png")
        let made = try await board.createReview(request: nil, card: "PETS-001", title: "Letters", question: nil, notes: nil, uploads: [],
                                                questions: [parsed.question], images: parsed.images, agent: "claude")
        XCTAssertEqual(made["questions"] as? [String], ["l"])
        XCTAssertTrue(exists("Pets/review/PETS-001-letters/specimen.png"))
        XCTAssertTrue(exists("Pets/review/PETS-001-letters/l-tailed.png"))
        let listed = try await board.listReviews(state: "pending", card: nil)
        let question = try XCTUnwrap((listed.first?["questions"] as? [[String: Any]])?.first)
        XCTAssertEqual(question["image"] as? String, "specimen.png")
        XCTAssertEqual(question["image_alt"] as? String, "The word hello")
        let options = try XCTUnwrap(question["options"] as? [[String: Any]])
        XCTAssertEqual(options[0]["image"] as? String, "l-tailed.png")
        XCTAssertEqual(options[0]["image_alt"] as? String, "A tailed l")

        // A later round names a file already in the folder, without sending it again.
        let again = Review.NewQuestion(id: "l2", question: "And this?", image: "l-tailed.png",
                                       options: [ReviewQuestionOption(id: "a", label: "A", image: "specimen.png")])
        _ = try await board.createReview(request: "PETS-001-letters", card: nil, title: nil, question: nil, notes: nil, uploads: [],
                                         questions: [again], agent: "claude")
        let text = try String(contentsOf: root.appendingPathComponent("Pets/review/PETS-001-letters/review.md"), encoding: .utf8)
        XCTAssertEqual(Review.parse(text, folder: "Pets/review/PETS-001-letters").questions.map(\.image), ["specimen.png", "l-tailed.png"])

        // A picture that is neither handed over nor in the folder is refused before anything is written.
        let missing = Review.NewQuestion(id: "m", question: "M?", options: [ReviewQuestionOption(id: "a", label: "A", image: "nope.png")])
        do {
            _ = try await board.createReview(request: nil, card: nil, title: "Missing", question: nil, notes: nil, uploads: [],
                                             questions: [missing], agent: "claude")
            XCTFail("a missing picture is refused")
        } catch is AgentBoardError {}
        XCTAssertFalse(exists("Pets/review/missing"))
        // Names with folders are refused when written, and base64 needs a name.
        let outside = try AppModel.agentQuestionWithImages(["id": "q", "question": "Q?", "image_file_name": "../x.png", "image_base64": png.base64EncodedString(), "options": [["id": "a", "label": "A"]]])
        do {
            _ = try await board.createReview(request: nil, card: nil, title: "Outside", question: nil, notes: nil, uploads: [],
                                             questions: [outside.question], images: outside.images, agent: "claude")
            XCTFail("a picture name with folders is refused")
        } catch is AgentBoardError {}
        XCTAssertThrowsError(try AppModel.agentQuestionWithImages(["id": "q", "question": "Q?", "image_base64": png.base64EncodedString(), "options": [["id": "a", "label": "A"]]]))
        XCTAssertThrowsError(try AppModel.uniqueImages([AgentBoard.ReviewImageFile(file: "a.png", data: png), AgentBoard.ReviewImageFile(file: "a.png", data: Data("other".utf8))]))
    }

    func testQuestionsAreAskedAnsweredAndHandled() async throws {
        let platforms = Review.NewQuestion(id: "platforms", question: "Where?", select: .many,
                                           options: [ReviewQuestionOption(id: "mac", label: "Mac"), ReviewQuestionOption(id: "ios", label: "iPhone")])
        let made = try await board.createReview(request: nil, card: "PETS-001", title: "Mail decisions", question: nil, notes: nil,
                                                uploads: [], questions: [providers(), platforms], agent: "claude")
        XCTAssertEqual(made["questions"] as? [String], ["providers", "platforms"])
        let file = "Pets/review/PETS-001-mail-decisions/review.md"
        XCTAssertTrue(exists(file))

        // Unanswered questions wait for the reviewer and cannot be handled.
        let pending = try await board.listReviews(state: "pending", card: nil)
        XCTAssertEqual(pending.first?["pending"] as? Int, 2)
        let listed = try XCTUnwrap(pending.first?["questions"] as? [[String: Any]])
        XCTAssertEqual(listed.first?["select"] as? String, "one")
        XCTAssertEqual(listed.first?["status"] as? String, "pending")
        XCTAssertEqual((listed.first?["options"] as? [[String: Any]])?.first?["detail"] as? String, "Smallest scope.")
        XCTAssertNil(listed.first?["answer"])
        let nothing = try await board.listReviews(state: nil, card: nil)
        XCTAssertTrue(nothing.isEmpty)
        do {
            _ = try await board.handleReviewItem(request: "PETS-001-mail-decisions", item: "providers", shippedTo: nil, keep: false)
            XCTFail("an unanswered question cannot be handled")
        } catch is AgentBoardError {}

        // The reviewer answers one, as the app does.
        var text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        text = try Review.applyAnswer(text, questionID: "providers", choices: ["imap"], other: nil, comment: "Gmail later", by: "sil")
        try write(file, text)

        let toHandle = try await board.waitForReviews(card: nil, timeout: 5, interval: 1)
        XCTAssertEqual(toHandle.count, 1)
        XCTAssertEqual((toHandle.first?["items"] as? [Any])?.count, 0)
        let answered = try XCTUnwrap(toHandle.first?["questions"] as? [[String: Any]])
        XCTAssertEqual(answered.map { $0["id"] as? String }, ["providers"], "only the answered question is listed")
        XCTAssertEqual(answered[0]["answer"] as? [String], ["imap"])
        XCTAssertEqual(answered[0]["answer_labels"] as? [String], ["iCloud and IMAP"])
        XCTAssertEqual(answered[0]["answered_by"] as? String, "sil")
        XCTAssertEqual(answered[0]["to_handle"] as? Bool, true)
        XCTAssertEqual(((answered[0]["comments"] as? [[String: Any]])?.first?["text"]) as? String, "Gmail later")

        do { _ = try await board.closeReview(request: "PETS-001-mail-decisions", force: false); XCTFail("not finished") } catch is AgentBoardError {}

        // Handling fixes the answer; the request stays while a question is unanswered.
        var result = try await board.handleReviewItem(request: "PETS-001-mail-decisions", item: "providers", shippedTo: nil, keep: false)
        XCTAssertEqual(result["pending"] as? Int, 1)
        XCTAssertNil(result["closed"])
        text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        XCTAssertNotNil(Review.parse(text, folder: "f").questions[0].handledAt)
        XCTAssertThrowsError(try Review.applyAnswer(text, questionID: "providers", choices: ["icloud"], other: nil, by: "sil"))

        // The last question is answered and handled: the request is cleared away.
        try write(file, try Review.applyAnswer(text, questionID: "platforms", choices: ["mac", "ios"], other: nil, by: "sil"))
        result = try await board.handleReviewItem(request: "PETS-001-mail-decisions", item: "platforms", shippedTo: nil, keep: false)
        XCTAssertEqual(result["closed"] as? Int, 1)
        XCTAssertFalse(exists(file))
    }

    func testQuestionsAreCheckedAndJoinAnExistingRequest() async throws {
        _ = try await board.createReview(request: nil, card: nil, title: "Dogs", question: nil, notes: nil, uploads: [upload("dog")], agent: "claude")
        // An id is unique across the request's items and questions.
        do {
            _ = try await board.createReview(request: "dogs", card: nil, title: nil, question: nil, notes: nil, uploads: [],
                                             questions: [providers(id: "dog")], agent: "claude")
            XCTFail("id taken by an item")
        } catch is AgentBoardError {}
        do {
            let empty = Review.NewQuestion(id: "q", question: "Anything?", options: [])
            _ = try await board.createReview(request: "dogs", card: nil, title: nil, question: nil, notes: nil, uploads: [], questions: [empty], agent: "claude")
            XCTFail("nothing to answer with")
        } catch is AgentBoardError {}
        do {
            _ = try await board.createReview(request: nil, card: nil, title: "Nothing", question: nil, notes: nil, uploads: [], agent: "claude")
            XCTFail("neither items nor questions")
        } catch is AgentBoardError {}

        _ = try await board.createReview(request: "dogs", card: nil, title: nil, question: nil, notes: nil, uploads: [],
                                         questions: [providers()], agent: "claude")
        let parsed = Review.parse(try String(contentsOf: root.appendingPathComponent("Pets/review/dogs/review.md"), encoding: .utf8), folder: "f")
        XCTAssertEqual(parsed.items.map(\.id), ["dog"])
        XCTAssertEqual(parsed.questions.map(\.id), ["providers"])
        XCTAssertEqual(parsed.summary.pending, 2)
    }
}

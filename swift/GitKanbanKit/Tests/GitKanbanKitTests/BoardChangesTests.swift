import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// What `wait_for_changes` is made of: the cursor, what counts as a change of a card, how two
/// reads are compared, and the wait itself on a real folder.
final class BoardChangeStateTests: XCTestCase {
    private func state(_ cards: [String: (String, String, Int)] = [:], reviews: [String: (String, Int)] = [:]) -> BoardChangeState {
        var state = BoardChangeState()
        for (id, card) in cards { state.cards[id] = .init(lane: card.0, digest: card.1, activity: card.2) }
        for (id, review) in reviews { state.reviews[id] = .init(digest: review.0, toHandle: review.1) }
        return state
    }

    private func read(_ state: BoardChangeState, titles: [String: String] = [:], activity: [String: [String]] = [:]) -> BoardChangeRead {
        var read = BoardChangeRead()
        read.state = state
        read.titles = titles
        read.activity = activity
        read.laneNames = ["todo": "To do", "doing": "Doing", "done": "Done"]
        return read
    }

    func testTheCursorRoundTripsAndIsStable() throws {
        let one = state(["P-1": ("todo", "aaaa", 2), "P-2": ("done", "bbbb", 0)], reviews: ["r": ("cccc", 1)])
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let cursor = one.cursor(at: date)
        XCTAssertTrue(cursor.hasPrefix("1."))
        XCTAssertFalse(cursor.contains("="), "safe to pass on a command line and in a file name")
        XCTAssertEqual(cursor, one.cursor(at: date), "the same state and time give the same cursor")
        let parsed = try BoardChangeState.parse(cursor: cursor)
        XCTAssertEqual(parsed.state, one)
        XCTAssertEqual(parsed.at, date)
        XCTAssertEqual(try BoardChangeState.parse(cursor: "  \(cursor)\n").state, one)
        XCTAssertEqual(try BoardChangeState.parse(cursor: BoardChangeState().cursor(at: date)).state, BoardChangeState())
    }

    func testABrokenCursorIsRefused() throws {
        let cursor = state(["P-1": ("todo", "aaaa", 0)]).cursor(at: Date())
        for bad in ["", "abc", "2.\(cursor.dropFirst(2))", "1.!!!!", "1.e30", String(cursor.dropLast(6))] {
            XCTAssertThrowsError(try BoardChangeState.parse(cursor: bad), bad) { XCTAssertTrue($0 is BoardChangeState.InvalidCursor) }
        }
        // A cursor edited by hand no longer matches its check: another lane for the card.
        var padded = String(cursor.dropFirst(2)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while padded.count % 4 != 0 { padded += "=" }
        let json = String(decoding: try XCTUnwrap(Data(base64Encoded: padded)), as: UTF8.self).replacingOccurrences(of: "todo", with: "done")
        let forged = "1." + Data(json.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertThrowsError(try BoardChangeState.parse(cursor: forged)) {
            XCTAssertTrue(($0 as? BoardChangeState.InvalidCursor)?.reason.contains("check") == true)
        }
    }

    func testDigestsAreStable() {
        // FNV-1a of "" and "a" are known values; the digest must never depend on the process.
        XCTAssertEqual(BoardChangeState.digest(""), "cbf29ce484")
        XCTAssertEqual(BoardChangeState.digest("a"), "af63dc4c86")
    }

    func testOnlyContentCountsAsAnEditOfACard() {
        let base = "---\nid: P-1\ntitle: T\nstatus: todo\nupdated_at: 2026-01-01T00:00:00Z\npriority: P2\n---\n\n# T\n\nBody.\n\n## Activity log\n\n- first\n- second\n\n## Other\n\nMore.\n"
        let (content, activity) = BoardChangeState.content(of: base)
        XCTAssertEqual(activity, ["first", "second"])
        XCTAssertFalse(content.contains("updated_at"))
        XCTAssertFalse(content.contains("status:"))
        XCTAssertFalse(content.contains("second"))
        XCTAssertTrue(content.contains("More."))

        // A move (status), a touch (updated_at) and a log entry are not edits ...
        let touched = base.replacingOccurrences(of: "status: todo", with: "status: done")
            .replacingOccurrences(of: "2026-01-01T00:00:00Z", with: "2026-02-02T00:00:00Z")
            .replacingOccurrences(of: "- second", with: "- second\n- third")
        XCTAssertEqual(BoardChangeState.content(of: touched).content, content)
        XCTAssertEqual(BoardChangeState.content(of: touched).activity, ["first", "second", "third"])
        // ... a field or the body is.
        XCTAssertNotEqual(BoardChangeState.content(of: base.replacingOccurrences(of: "P2", with: "P1")).content, content)
        XCTAssertNotEqual(BoardChangeState.content(of: base.replacingOccurrences(of: "Body.", with: "Body!")).content, content)
        // No log at all.
        XCTAssertEqual(BoardChangeState.content(of: "# T\n").activity, [])
    }

    func testTwoReadsGiveTheChanges() {
        let old = state(["P-1": ("todo", "a", 1), "P-2": ("todo", "b", 0), "P-3": ("todo", "c", 0), "P-4": ("doing", "d", 0), "P-5": ("todo", "e", 3)],
                        reviews: ["r1": ("x", 0), "r2": ("y", 1), "r3": ("z", 1)])
        let new = state(["P-1": ("doing", "a", 3), "P-2": ("todo", "B", 0), "P-3": ("todo", "c", 0), "P-5": ("todo", "e", 3), "P-6": ("todo", "f", 0)],
                        reviews: ["r1": ("x2", 2), "r2": ("y", 1), "r3": ("z", 0), "r4": ("w", 0)])
        let found = BoardChangeState.changes(from: old, to: read(new, titles: ["P-1": "One", "P-6": "Six"], activity: ["P-1": ["a", "b", "c"]]))
        XCTAssertEqual(found.map { "\($0.event.rawValue) \($0.card ?? $0.request ?? "")" },
                       ["card_moved P-1", "activity P-1", "card_updated P-2", "card_created P-6", "card_deleted P-4", "review_decided r1", "review_created r4"])
        XCTAssertEqual(found[0].from, "To do")
        XCTAssertEqual(found[0].lane, "Doing")
        XCTAssertEqual(found[0].title, "One")
        XCTAssertEqual(found[1].entries, ["b", "c"], "only the new entries")
        XCTAssertEqual(found[5].toHandle, 2)
        // Nothing changed, nothing reported: a handled review (fewer to handle) is not an event.
        XCTAssertEqual(BoardChangeState.changes(from: new, to: read(new)), [])
        XCTAssertEqual(found[0].dictionary["from"] as? String, "To do")
    }

    func testAShorterLogIsAnEditNotActivity() {
        let found = BoardChangeState.changes(from: state(["P-1": ("todo", "a", 3)]), to: read(state(["P-1": ("todo", "a", 2)])))
        XCTAssertEqual(found.map(\.event), [.cardUpdated])
    }

    func testFilteringByCardAndEvents() {
        let all = [BoardChange(event: .cardMoved, card: "PETS-3"), BoardChange(event: .activity, card: "PETS-3"),
                   BoardChange(event: .activity, card: "PETS-30"), BoardChange(event: .reviewDecided, card: "PETS-3", request: "r")]
        XCTAssertEqual(BoardChangeState.filter(all, card: nil, events: nil).count, 4)
        XCTAssertEqual(BoardChangeState.filter(all, card: "pets-3", events: nil).map(\.event), [.cardMoved, .activity, .reviewDecided])
        XCTAssertEqual(BoardChangeState.filter(all, card: "PETS-3-walk-the-dog.md", events: nil).count, 3, "a file name finds its card")
        XCTAssertEqual(BoardChangeState.filter(all, card: nil, events: [.activity]).count, 2)
        XCTAssertEqual(BoardChangeState.filter(all, card: "PETS-3", events: [.activity, .reviewDecided]).count, 2)
        XCTAssertEqual(BoardChangeEvent.parse("comment"), .activity)
        XCTAssertEqual(BoardChangeEvent.parse("Review-Decided"), .reviewDecided)
        XCTAssertNil(BoardChangeEvent.parse("pushed"))
    }
}

/// `waitForChanges` on a real board in a folder.
final class BoardChangeWaitTests: XCTestCase {
    private var root: URL!
    private var board: AgentBoard!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gk-changes-\(UUID().uuidString)", isDirectory: true)
        try write("README.md", "---\nconfig: board\nreview_path: \"review\"\nlanes:\n  - id: todo\n    name: To do\n    folder: \"1. To do\"\n    status: todo\n  - id: doing\n    name: Doing\n    folder: \"2. Doing\"\n    status: in-progress\n---\n")
        try write("Pets/README.md", "---\nconfig: project\nproject: Pets\nlanes: []\n---\n")
        try write("Pets/1. To do/PETS-001-dogs.md", CardText.make(id: "PETS-001", title: "Dogs", project: "Pets", status: "todo"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Pets/2. Doing"), withIntermediateDirectories: true)
        board = AgentBoard(source: LocalFolderSource(root: root, securityScoped: false), folder: "Pets")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func names(_ answer: [String: Any]) -> [String] {
        (answer["changes"] as? [[String: Any]] ?? []).map { "\($0["event"] as? String ?? "") \($0["card"] as? String ?? "")" }
    }

    func testTheFirstCallReturnsAtOnceWithACursorAndTheNextOnesSeeChanges() async throws {
        let started = Date()
        let first = try await board.waitForChanges(card: nil, since: nil, events: nil, timeout: 60)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "no waiting without a cursor")
        XCTAssertEqual(first["initial"] as? Bool, true)
        XCTAssertEqual(names(first), [])
        let cursor = try XCTUnwrap(first["cursor"] as? String)

        let quiet = try await board.waitForChanges(card: nil, since: cursor, events: nil, timeout: 0)
        XCTAssertEqual(quiet["timed_out"] as? Bool, true)
        XCTAssertEqual(quiet["cursor"] as? String, cursor, "same board, same state")

        _ = try await board.updateCard("PETS-001", lane: "doing", activity: "Started.", agent: "tester")
        let created = try await board.createCard(title: "Cats", lane: nil, body: nil, fields: [], createdBy: "tester")
        let newID = try XCTUnwrap(created["id"] as? String)
        let moved = try await board.waitForChanges(card: nil, since: cursor, events: nil, timeout: 0)
        XCTAssertEqual(Set(names(moved)), ["card_moved PETS-001", "activity PETS-001", "card_created \(newID)"])
        XCTAssertEqual(moved["timed_out"] as? Bool, false)
        let next = try XCTUnwrap(moved["cursor"] as? String)

        // The cursor moved on: the same changes are not reported again.
        let after = try await board.waitForChanges(card: nil, since: next, events: nil, timeout: 0)
        XCTAssertEqual(names(after), [])
        // A filter on the old cursor.
        let onlyMoves = try await board.waitForChanges(card: "PETS-001", since: cursor, events: [.cardMoved], timeout: 0)
        XCTAssertEqual(names(onlyMoves), ["card_moved PETS-001"])
        // An edit of the body is an edit, not activity.
        _ = try await board.updateCard("PETS-001", body: "# Dogs\n\nNew text.", agent: "tester")
        let edited = try await board.waitForChanges(card: nil, since: next, events: nil, timeout: 0)
        XCTAssertEqual(names(edited), ["card_updated PETS-001"])
    }

    func testItWaitsUntilSomethingChanges() async throws {
        let initial = try await board.waitForChanges(card: nil, since: nil, events: nil, timeout: 0)
        let cursor = try XCTUnwrap(initial["cursor"] as? String)
        let board = self.board!
        let writer = Task {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            _ = try await board.updateCard("PETS-001", activity: "Later.", agent: "tester")
        }
        let started = Date()
        let answer = try await board.waitForChanges(card: "PETS-001", since: cursor, events: [.activity], timeout: 30, interval: 1)
        try await writer.value
        XCTAssertEqual(names(answer), ["activity PETS-001"])
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
        XCTAssertEqual(answer["timed_out"] as? Bool, false)
    }

    func testAReviewRequestShowsUpAndAnAnswerIsADecision() async throws {
        let initial = try await board.waitForChanges(card: nil, since: nil, events: nil, timeout: 0)
        let cursor = try XCTUnwrap(initial["cursor"] as? String)
        let question = Review.NewQuestion(id: "q", question: "Which?",
                                          options: [ReviewQuestionOption(id: "a", label: "A"), ReviewQuestionOption(id: "b", label: "B")])
        let made = try await board.createReview(request: nil, card: "PETS-001", title: "Pick", question: nil, notes: nil, uploads: [],
                                                questions: [question], agent: "tester")
        let request = try XCTUnwrap(made["request"] as? String)
        let created = try await board.waitForChanges(card: nil, since: cursor, events: [.reviewCreated, .reviewDecided], timeout: 0)
        let list = try XCTUnwrap(created["changes"] as? [[String: Any]])
        XCTAssertEqual(list.map { $0["event"] as? String }, ["review_created"])
        XCTAssertEqual(list.first?["request"] as? String, request)
        XCTAssertEqual(list.first?["card"] as? String, "PETS-001")
        let next = try XCTUnwrap(created["cursor"] as? String)

        // The reviewer answers: the request file changes the way the review screens write it.
        let file = root.appendingPathComponent("Pets/review/\(request)/review.md")
        var text = try String(contentsOf: file, encoding: .utf8)
        text = try Review.applyAnswer(text, questionID: "q", choices: ["a"], other: nil, comment: nil, by: "sil")
        try Data(text.utf8).write(to: file)
        let decided = try await board.waitForChanges(card: nil, since: next, events: nil, timeout: 0)
        XCTAssertEqual((decided["changes"] as? [[String: Any]])?.map { $0["event"] as? String }, ["review_decided"], "\(decided)\n\(text)")
    }

    func testABadCursorAndAnUnreadableCardAreErrors() async throws {
        do {
            _ = try await board.waitForChanges(card: nil, since: "1.nope", events: nil, timeout: 0)
            XCTFail("a bad cursor was accepted")
        } catch let error as AgentBoardError {
            XCTAssertTrue(error.message.contains("without it to get a new cursor"), error.message)
        }
    }
}

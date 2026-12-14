import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// Answers chosen in a request with several things to answer are held, and one Send writes
/// them all together. Over a real temporary folder board, like the other review tests.
@MainActor
final class ReviewHeldAnswersTests: XCTestCase {
    private var root: URL!
    private var board: URL!
    private var suite: String!
    private let path = "Tasks/Mail/review/MAIL-1-icons/review.md"

    private let reviewText = """
    ---
    config: review
    id: MAIL-1-icons
    title: Icons
    requested_by: claude
    items:
      - id: icon-a
        file: a.png
        status: pending
        comments: []
      - id: icon-b
        file: b.png
        status: pending
        comments: []
      - id: icon-c
        file: c.png
        status: pending
        comments: []
      - id: dog-v1
        file: dog-v1.png
        group: dog
        pick: one
        status: approved
        decided_by: sil
        decided_at: 2026-11-20T10:00:00Z
        comments: []
      - id: dog-v2
        file: dog-v2.png
        group: dog
        pick: one
        status: pending
        comments: []
    questions:
      - id: order
        question: Which first?
        select: one
        options: [icons, dogs]
        comments: []
    ---
    """

    private let singleText = """
    ---
    config: review
    id: MAIL-1-icons
    title: Icons
    requested_by: claude
    items:
      - id: icon-a
        file: a.png
        status: pending
        comments: []
    ---
    """

    override func setUp() async throws {
        suite = "held-answers-\(UUID().uuidString)"
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        board = root.appendingPathComponent("Board", isDirectory: true)
        try write("Tasks/README.md", """
        ---
        config: board
        review_path: review
        lanes:
          - id: todo
            name: To do
            folder: "1. To do"
            status: todo
        users:
          - id: sil
            github: \(NSUserName())
        ---
        """)
        try write("Tasks/Mail/README.md", "---\nconfig: project\nproject: Mail\nlanes: []\n---\n")
        try FileManager.default.createDirectory(at: board.appendingPathComponent("Tasks/Mail/1. To do"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        AppModel.removeTestStorage(suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String) throws {
        let url = board.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private func raw() throws -> String { try String(contentsOf: board.appendingPathComponent(path), encoding: .utf8) }
    private func onDisk() throws -> ReviewRequest { Review.parse(try raw(), folder: "f") }

    private func open(_ text: String) async throws -> AppModel {
        try write(path, text)
        let model = AppModel.testing(suite: suite, keychainService: suite)
        let entry = AddedRepo(namespace: "folder", name: "Projects", branch: "", isPrivate: true,
                              boards: [SelectedBoard(folder: "Tasks/Mail", name: "Mail")],
                              kind: .localFolder(path: board.path, bookmark: nil))
        await model.openBoard(entry, folder: "Tasks/Mail")
        XCTAssertNil(model.errorMessage)
        return model
    }

    private func request(_ model: AppModel) throws -> ReviewRequest { try XCTUnwrap(model.reviews.first) }
    private func item(_ request: ReviewRequest, _ id: String) throws -> ReviewItem { try XCTUnwrap(request.items.first { $0.id == id }) }

    func testChoosingWritesNothingAndSendWritesEverythingTogether() async throws {
        let model = try await open(reviewText)
        let start = try raw()
        let r = try request(model)
        XCTAssertTrue(r.holdsAnswers)
        let a = await model.submitDecision(r, item: try item(r, "icon-a"), status: .approved)
        let b = await model.submitDecision(r, item: try item(r, "icon-b"), status: .changesRequested, comment: "Rounder")
        let c = await model.submitDecision(r, item: try item(r, "icon-c"), status: .rejected)
        let q = await model.submitAnswer(r, question: try XCTUnwrap(r.questions.first), choices: ["dogs"], other: nil, comment: "Dogs sell")
        XCTAssertTrue(a && b && c && q)
        XCTAssertEqual(model.heldCount(r), 4)
        XCTAssertEqual(try raw(), start, "choosing writes nothing")
        XCTAssertEqual(model.shownStatus(r, try item(r, "icon-b")), .changesRequested)
        XCTAssertEqual(try item(r, "icon-b").status, .pending, "the file itself is unchanged")

        let sent = await model.sendHeldAnswers(r)
        XCTAssertTrue(sent)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.heldCount(r), 0)
        let after = try onDisk()
        XCTAssertEqual(try item(after, "icon-a").status, .approved)
        XCTAssertEqual(try item(after, "icon-b").status, .changesRequested)
        XCTAssertEqual(try item(after, "icon-b").comments.map(\.text), ["Rounder"])
        XCTAssertEqual(try item(after, "icon-c").status, .rejected)
        XCTAssertEqual(after.questions.first?.answer, ["dogs"])
        XCTAssertEqual(after.questions.first?.comments.map(\.text), ["Dogs sell"])
    }

    func testHeldAnswersHaveTheirOwnStateAndStopWaitingOnlyOnceSent() async throws {
        let model = try await open(reviewText)
        let r = try request(model)
        let a = try item(r, "icon-a")
        let entryA = ReviewEntry.item(a)
        let entryQ = ReviewEntry.question(try XCTUnwrap(r.questions.first))
        XCTAssertEqual(model.markState(r, entryA), .waiting)
        XCTAssertEqual(model.markState(r, .item(try item(r, "dog-v1"))), .decided(.approved))
        let waiting = model.waitingCount(r)
        XCTAssertEqual(waiting, 5, "four files and a question wait")

        _ = await model.submitDecision(r, item: a, status: .approved)
        _ = await model.submitAnswer(r, question: try XCTUnwrap(r.questions.first), choices: ["dogs"], other: nil, comment: nil)
        XCTAssertEqual(model.markState(r, entryA), .held)
        XCTAssertEqual(model.markState(r, entryQ), .held)
        XCTAssertEqual(model.markState(r, .item(try item(r, "icon-b"))), .waiting)
        XCTAssertEqual(model.heldWaitingCount(r), 2)
        XCTAssertEqual(model.waitingCount(r), 3)
        XCTAssertEqual(r.summary.pending, waiting, "what is written is unchanged")

        // Taking a file back to waiting, or clearing, returns it to unanswered.
        model.clearHeld(r, itemID: a.id)
        XCTAssertEqual(model.markState(r, entryA), .waiting)
        model.clearHeld(r)
        XCTAssertEqual(model.markState(r, entryQ), .waiting)
        XCTAssertEqual(model.waitingCount(r), waiting)

        // An already decided file changed and not sent is held too; sent, it is decided.
        _ = await model.submitDecision(r, item: try item(r, "icon-a"), status: .rejected)
        _ = await model.submitDecision(r, item: try item(r, "icon-b"), status: .approved)
        XCTAssertEqual(model.markState(r, entryA), .held)
        let sent = await model.sendHeldAnswers(r)
        XCTAssertTrue(sent)
        let after = try request(model)
        XCTAssertEqual(model.markState(after, .item(try item(after, "icon-a"))), .decided(.rejected))
        XCTAssertEqual(model.heldWaitingCount(after), 0)
    }

    func testAChosenAnswerCanBeChangedOrCleared() async throws {
        let model = try await open(reviewText)
        let r = try request(model)
        await model.submitDecision(r, item: try item(r, "icon-a"), status: .approved)
        await model.submitDecision(r, item: try item(r, "icon-a"), status: .rejected)
        XCTAssertEqual(model.shownStatus(r, try item(r, "icon-a")), .rejected)
        XCTAssertEqual(model.heldCount(r), 1)
        model.clearHeld(r, itemID: "icon-a")
        XCTAssertEqual(model.heldCount(r), 0)
        XCTAssertEqual(model.shownStatus(r, try item(r, "icon-a")), .pending)
    }

    func testChangesNeedsACommentWhenChosen() async throws {
        let model = try await open(reviewText)
        let r = try request(model)
        let held = await model.submitDecision(r, item: try item(r, "icon-a"), status: .changesRequested)
        XCTAssertFalse(held)
        XCTAssertEqual(model.errorMessage, ReviewDecisionRule.commentRequired)
        XCTAssertEqual(model.heldCount(r), 0)
    }

    func testPickAndAnotherApprovalOfTheGroupConflictsAtSendAndKeepsTheChoices() async throws {
        let model = try await open(reviewText)
        let start = try raw()
        let r = try request(model)
        // dog-v1 is approved; approving dog-v2 as well breaks "pick one".
        await model.submitDecision(r, item: try item(r, "dog-v2"), status: .approved)
        await model.submitDecision(r, item: try item(r, "icon-a"), status: .approved)
        let sent = await model.sendHeldAnswers(r)
        XCTAssertFalse(sent)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.heldCount(r), 2, "the choices stay when sending fails")
        XCTAssertEqual(try raw(), start)
    }

    func testPickingChoosesTheOptionAndRejectsTheOthersWhenSent() async throws {
        let model = try await open(reviewText)
        let r = try request(model)
        await model.submitPick(r, item: try item(r, "dog-v2"))
        XCTAssertEqual(model.shownStatus(r, try item(r, "dog-v2")), .approved)
        XCTAssertEqual(model.shownStatus(r, try item(r, "dog-v1")), .rejected)
        let sent = await model.sendHeldAnswers(r)
        XCTAssertTrue(sent)
        let after = try onDisk()
        XCTAssertEqual(try item(after, "dog-v2").status, .approved)
        XCTAssertEqual(try item(after, "dog-v1").status, .rejected)
    }

    func testTheSendEditsAreOneListInFileOrder() throws {
        let r = Review.parse(reviewText, folder: "f")
        var held = HeldReviewAnswers()
        held.decisions["icon-b"] = HeldDecision(status: .changesRequested, comment: "Rounder")
        held.decisions["icon-a"] = HeldDecision(status: .approved)
        held.answers["order"] = HeldQuestionAnswer(choices: ["icons"], other: nil, comment: "Soon")
        let at = Date()
        let edits = r.edits(sending: held, by: "sil", at: at)
        XCTAssertEqual(edits.map(\.summary), [
            "approved on icon-a", "changes requested on icon-b", "comment on icon-b",
            "answer to order", "comment on order",
        ])
    }

    func testARequestWithOneThingAnswersAtOnce() async throws {
        let model = try await open(singleText)
        let r = try request(model)
        XCTAssertFalse(r.holdsAnswers)
        let written = await model.submitDecision(r, item: try item(r, "icon-a"), status: .approved)
        XCTAssertTrue(written)
        XCTAssertEqual(model.heldCount(r), 0)
        XCTAssertEqual(try item(try onDisk(), "icon-a").status, .approved)
    }

    // MARK: A typed comment goes with the decision

    /// Every way of deciding takes the comment along: the verdict and the words are both written.
    func testDecisionsCarryTheTypedComment() async throws {
        for status in [ReviewStatus.approved, .rejected, .acknowledged, .changesRequested] {
            let model = try await open(singleText)
            let r = try request(model)
            let written = await model.submitDecision(r, item: try item(r, "icon-a"), status: status, comment: "  Nice, but watch the corners  ")
            XCTAssertTrue(written)
            let after = try item(try onDisk(), "icon-a")
            XCTAssertEqual(after.status, status)
            XCTAssertEqual(after.comments.map(\.text), ["Nice, but watch the corners"], "\(status)")
        }
    }

    /// A marked-up image goes with its words: the typed note and the pins' text are one comment,
    /// whichever way the file is decided, and a drawing with no words cannot stand in for the
    /// comment a change request needs.
    func testDecisionsWithADrawingCarryTheNoteAndThePins() async throws {
        let pin = ReviewMarkupItem(kind: .pin, color: "red", points: [ReviewMarkupPoint(x: 0.3, y: 0.4)], text: "Footer is clipped")
        let stroke = ReviewMarkupItem(kind: .stroke, color: "green", points: [ReviewMarkupPoint(x: 0.1, y: 0.1), ReviewMarkupPoint(x: 0.2, y: 0.3)])
        let marked = ReviewMarkupDocument(items: [stroke, pin])
        let expected = "Too tight\n\nPins on the image:\n" + marked.pinLines.joined(separator: "\n")
        XCTAssertTrue(expected.contains("Footer is clipped"))
        for status in [ReviewStatus.approved, .rejected, .acknowledged, .changesRequested] {
            let model = try await open(singleText)
            let r = try request(model)
            let written = await model.submitDecision(r, item: try item(r, "icon-a"), status: status, comment: marked.comment(note: " Too tight "))
            XCTAssertTrue(written, "\(status)")
            XCTAssertEqual(try item(try onDisk(), "icon-a").comments.map(\.text), [expected], "\(status)")
        }
        // A pick takes the same comment (held, then sent).
        let model = try await open(reviewText)
        let r = try request(model)
        _ = await model.submitPick(r, item: try item(r, "dog-v2"), comment: marked.comment(note: "Too tight"))
        let sent = await model.sendHeldAnswers(r)
        XCTAssertTrue(sent)
        XCTAssertEqual(try item(try onDisk(), "dog-v2").comments.map(\.text), [expected])

        // Strokes alone say nothing in words: changes cannot be requested with them and no note.
        let bare = try await open(singleText)
        let br = try request(bare)
        let drawingOnly = ReviewMarkupDocument(items: [stroke]).comment(note: "")
        XCTAssertEqual(drawingOnly, "")
        let refused = await bare.submitDecision(br, item: try item(br, "icon-a"), status: .changesRequested, comment: drawingOnly)
        XCTAssertFalse(refused)
        // Pins are words: a pin alone is enough, and without a note the comment is the pins.
        let pinned = await bare.submitDecision(br, item: try item(br, "icon-a"), status: .changesRequested,
                                               comment: ReviewMarkupDocument(items: [pin]).comment(note: ""))
        XCTAssertTrue(pinned)
        XCTAssertEqual(try item(try onDisk(), "icon-a").comments.map(\.text).first?.hasPrefix("Pins on the image:"), true)
    }

    func testBackToWaitingCarriesTheComment() async throws {
        let model = try await open(singleText)
        var r = try request(model)
        _ = await model.submitDecision(r, item: try item(r, "icon-a"), status: .approved)
        r = try request(model)
        _ = await model.submitDecision(r, item: try item(r, "icon-a"), status: .pending, comment: "Wait, one more thing")
        let after = try item(try onDisk(), "icon-a")
        XCTAssertEqual(after.status, .pending)
        XCTAssertEqual(after.comments.map(\.text), ["Wait, one more thing"])
    }

    /// A held decision holds the comment with it, and sending writes both.
    func testHeldDecisionHoldsTheComment() async throws {
        let model = try await open(reviewText)
        let r = try request(model)
        let start = try raw()
        _ = await model.submitDecision(r, item: try item(r, "icon-a"), status: .approved, comment: "Love it")
        XCTAssertEqual(model.held(r).decisions["icon-a"]?.comment, "Love it")
        XCTAssertEqual(try raw(), start)
        let sent = await model.sendHeldAnswers(r)
        XCTAssertTrue(sent)
        let after = try item(try onDisk(), "icon-a")
        XCTAssertEqual(after.status, .approved)
        XCTAssertEqual(after.comments.map(\.text), ["Love it"])
    }

    /// Picking an option takes the comment, held or not.
    func testPickCarriesTheComment() async throws {
        let model = try await open(reviewText)
        let r = try request(model)
        _ = await model.submitPick(r, item: try item(r, "dog-v2"), comment: "This dog")
        let sent = await model.sendHeldAnswers(r)
        XCTAssertTrue(sent)
        let after = try onDisk()
        XCTAssertEqual(try item(after, "dog-v2").status, .approved)
        XCTAssertEqual(try item(after, "dog-v1").status, .rejected)
        XCTAssertEqual(try item(after, "dog-v2").comments.map(\.text), ["This dog"])
    }

    /// A bulk decision carries one file's note on that file only, in one write.
    func testBulkDecisionCommentsOnlyTheNamedFile() async throws {
        let model = try await open(reviewText)
        let r = try request(model)
        let ok = await model.decide(r, itemIDs: ["icon-a", "icon-b"], status: .approved, comment: "Only a", commentOn: ["icon-a"])
        XCTAssertTrue(ok)
        let after = try onDisk()
        XCTAssertEqual(try item(after, "icon-a").status, .approved)
        XCTAssertEqual(try item(after, "icon-b").status, .approved)
        XCTAssertEqual(try item(after, "icon-a").comments.map(\.text), ["Only a"])
        XCTAssertTrue(try item(after, "icon-b").comments.isEmpty)
    }

    /// A refused decision writes nothing, so the caller keeps the draft.
    func testRefusedDecisionReturnsFalse() async throws {
        let model = try await open(singleText)
        let r = try request(model)
        let written = await model.submitDecision(r, item: try item(r, "icon-a"), status: .changesRequested, comment: "  ")
        XCTAssertFalse(written)
        XCTAssertTrue(try item(try onDisk(), "icon-a").comments.isEmpty)
    }

    /// What the agent reads for an approved file: the decision and the comment, both.
    func testAgentSeesApprovalAndComment() async throws {
        let model = try await open(singleText)
        let r = try request(model)
        _ = await model.submitDecision(r, item: try item(r, "icon-a"), status: .approved, comment: "Ship it, but make the edge softer")
        let described = AgentBoard.describe(try item(try onDisk(), "icon-a"))
        XCTAssertEqual(described["status"] as? String, "approved")
        XCTAssertEqual(described["to_handle"] as? Bool, true)
        let comments = try XCTUnwrap(described["comments"] as? [[String: Any]])
        XCTAssertEqual(comments.first?["text"] as? String, "Ship it, but make the edge softer")
    }

    // MARK: Annotations on a video

    private let videoText = """
    ---
    config: review
    id: MAIL-1-icons
    title: Intro
    requested_by: claude
    items:
      - id: intro
        file: intro.mp4
        kind: video
        preview: intro.png
        status: pending
        comments: []
      - id: icon-a
        file: a.png
        status: pending
        comments: []
    ---
    """

    private func videoAnnotation(_ time: Double, _ note: String) -> ReviewVideoAnnotationAttachment {
        let marks = [ReviewMarkupItem(kind: .ellipse, color: "red", points: [ReviewMarkupPoint(x: 0.1, y: 0.2), ReviewMarkupPoint(x: 0.3, y: 0.4)])]
        return ReviewVideoAnnotationAttachment(annotation: ReviewVideoAnnotation(time: time, note: note, items: marks),
                                               png: Data("png \(note)".utf8))
    }

    /// Held with the changes reply, then sent: the general comment, then one comment per
    /// annotation in time order, each with its marked frame saved next to the request.
    func testVideoAnnotationsAreHeldAndSentWithTheChangesReply() async throws {
        let model = try await open(videoText)
        let r = try request(model)
        let video = try item(r, "intro")
        XCTAssertEqual(video.kind, .video)
        let drawn = [videoAnnotation(9.5, "Cut here"), videoAnnotation(2, "Logo late")]
        model.setVideoAnnotations(ReviewVideoAnnotations(drawn.map(\.annotation)), request: r, item: video)
        let chosen = await model.submitDecision(r, item: video, status: .changesRequested, comment: "Tighter edit",
                                                videoAnnotations: drawn)
        XCTAssertTrue(chosen)
        XCTAssertNil(r.problem(sending: model.held(r)), "the drawings explain the change")
        XCTAssertEqual(model.videoAnnotations(r, item: video).count, 2, "kept while the answer is only chosen")
        let sent = await model.sendHeldAnswers(r)
        XCTAssertTrue(sent)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.videoAnnotations(r, item: video).isEmpty, "sent, so nothing is left to draft")

        let after = try item(try onDisk(), "intro")
        XCTAssertEqual(after.status, .changesRequested)
        XCTAssertEqual(after.comments.count, 3)
        XCTAssertEqual(after.comments[0].text, "Tighter edit")
        XCTAssertNil(after.comments[0].image)
        let readings = after.comments.dropFirst().compactMap { ReviewVideoAnnotation.parse($0.text) }
        XCTAssertEqual(readings.map(\.timeLabel), ["0:02.0", "0:09.5"])
        XCTAssertEqual(readings.map(\.note), ["Logo late", "Cut here"])
        for comment in after.comments.dropFirst() {
            let file = try XCTUnwrap(comment.image)
            XCTAssertTrue(file.hasPrefix("annotations/intro-"))
            let saved = try Data(contentsOf: board.appendingPathComponent("Tasks/Mail/review/MAIL-1-icons/\(file)"))
            XCTAssertTrue(String(decoding: saved, as: UTF8.self).hasPrefix("png "))
        }
        let described = AgentBoard.describe(after)
        let comments = try XCTUnwrap(described["comments"] as? [[String: Any]])
        let first = try XCTUnwrap(comments[1]["video_annotation"] as? [String: Any])
        XCTAssertEqual(first["time_seconds"] as? Double, 2)
        XCTAssertEqual(first["frame"] as? String, after.comments[1].image)
    }

    /// Annotations alone explain the change: no written comment is needed.
    func testVideoAnnotationsWithoutACommentAnswerAtOnceInASingleRequest() async throws {
        let single = videoText.replacingOccurrences(of: """
          - id: icon-a
            file: a.png
            status: pending
            comments: []

        """, with: "")
        let model = try await open(single)
        let r = try request(model)
        XCTAssertFalse(r.holdsAnswers)
        let written = await model.submitDecision(r, item: try item(r, "intro"), status: .changesRequested,
                                                 videoAnnotations: [videoAnnotation(1, "")])
        XCTAssertTrue(written)
        let after = try item(try onDisk(), "intro")
        XCTAssertEqual(after.status, .changesRequested)
        XCTAssertEqual(after.comments.map(\.text), [videoAnnotation(1, "").annotation.commentText])
    }

    func testVideoAnnotationsOnAnImageAreRefused() async throws {
        let model = try await open(videoText)
        let r = try request(model)
        let chosen = await model.submitDecision(r, item: try item(r, "icon-a"), status: .changesRequested,
                                                videoAnnotations: [videoAnnotation(1, "x")])
        XCTAssertFalse(chosen)
        XCTAssertEqual(model.heldCount(r), 0)
    }
}

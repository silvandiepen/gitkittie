import CoreGraphics
import GitKittieKit
import UniformTypeIdentifiers
import XCTest
@testable import GitKanbanKit

/// Suggestions are only written when accepted (GITKITTIE-152).
final class DraftSuggestionTests: XCTestCase {
    private let ticket = AIGeneratedTicket(
        title: "Login button is cut off", description: "The button runs past the edge on small phones.",
        priority: "p1", type: "bug")

    private func proposed(current: DraftFields = DraftFields()) -> DraftSuggestionSet {
        var set = DraftSuggestionSet()
        set.propose(ticket, current: current, priorities: ["p1", "p2"], types: ["bug", "feature"])
        return set
    }

    func testAModelDraftIsOnlyAListOfProposalsUntilAccepted() {
        let typed = DraftFields(title: "login", body: "my own notes", priority: "", type: "")
        let fields = typed
        let set = proposed(current: typed)
        XCTAssertEqual(set.items.map(\.kind), [.title, .description, .priority, .type])
        XCTAssertEqual(fields, typed, "proposing writes nothing")
        XCTAssertEqual(fields, typed, "the set holds no reference to the fields")
    }

    func testAcceptingOneWritesOnlyThatOneAndLeavesTheRestWaiting() throws {
        var set = proposed()
        var fields = DraftFields()
        let title = try XCTUnwrap(set.items.first { $0.kind == .title })
        set.accept(title.id, into: &fields)
        XCTAssertEqual(fields, DraftFields(title: "Login button is cut off"))
        XCTAssertEqual(set.items.map(\.kind), [.description, .priority, .type])
    }

    func testRejectingDropsItAndWritesNothing() throws {
        var set = proposed()
        let fields = DraftFields(title: "mine")
        let description = try XCTUnwrap(set.items.first { $0.kind == .description })
        set.reject(description.id)
        XCTAssertEqual(set.items.map(\.kind), [.title, .priority, .type])
        XCTAssertEqual(fields, DraftFields(title: "mine"))
    }

    func testAcceptedDescriptionIsAddedUnderWhatTheUserWroteNeverOverIt() throws {
        var set = proposed()
        var fields = DraftFields(body: "  Seen on the iPhone SE.  ")
        let description = try XCTUnwrap(set.items.first { $0.kind == .description })
        set.accept(description.id, into: &fields)
        XCTAssertEqual(fields.body, "Seen on the iPhone SE.\n\nThe button runs past the edge on small phones.")
    }

    func testWhatWouldNotChangeAnythingOrTheBoardDoesNotKnowIsNotProposed() {
        var set = DraftSuggestionSet()
        let current = DraftFields(title: " Login button is cut off ", body: "", priority: "p1", type: "")
        set.propose(ticket, current: current, priorities: ["p1"], types: ["feature"])
        // Same title, same priority, unknown type: only the description is left.
        XCTAssertEqual(set.items.map(\.kind), [.description])
    }

    func testProposingAgainReplacesTheEarlierProposalOfThatKind() {
        var set = proposed()
        var again = ticket
        again.title = "Login button clipped"
        set.propose(again, current: DraftFields(), priorities: ["p1", "p2"], types: ["bug"])
        XCTAssertEqual(set.items.filter { $0.kind == .title }.map(\.value), ["Login button clipped"])
        XCTAssertEqual(set.items.count, 4)
    }

    func testASplitTaskIsHandedBackToBeCreatedAndTouchesNoField() throws {
        var set = DraftSuggestionSet()
        let other = AIGeneratedTicket(title: "Add dark mode", description: "Follow the system.")
        set.proposeSplit([ticket, other])
        XCTAssertEqual(set.items.map(\.kind), [.splitTask, .splitTask])
        var fields = DraftFields(title: "two things")
        let second = try XCTUnwrap(set.items.last)
        XCTAssertEqual(set.accept(second.id, into: &fields), other)
        XCTAssertEqual(fields, DraftFields(title: "two things"))
        let first = try XCTUnwrap(set.items.first)
        set.reject(first.id)
        XCTAssertTrue(set.isEmpty)
    }

    func testAnAnsweredSuggestionCannotBeAcceptedTwice() throws {
        var set = proposed()
        var fields = DraftFields()
        let title = try XCTUnwrap(set.items.first)
        set.accept(title.id, into: &fields)
        fields.title = "changed after"
        set.accept(title.id, into: &fields)
        XCTAssertEqual(fields.title, "changed after")
    }
}

final class DictationTextTests: XCTestCase {
    func testDictatedWordsJoinWhatWasAlreadyTyped() {
        XCTAssertEqual(DictationText.merged(base: "", transcript: "  fix the door "), "fix the door")
        XCTAssertEqual(DictationText.merged(base: "Fix", transcript: "the door"), "Fix the door")
        XCTAssertEqual(DictationText.merged(base: "Fix ", transcript: "the door"), "Fix the door")
        XCTAssertEqual(DictationText.merged(base: "Fix the door", transcript: ""), "Fix the door")
    }

    func testTheRecogniserRevisingItsGuessDoesNotStackUp() {
        // Each update replaces the transcript, not appends to the last result.
        let base = "Notes:"
        XCTAssertEqual(DictationText.merged(base: base, transcript: "fix"), "Notes: fix")
        XCTAssertEqual(DictationText.merged(base: base, transcript: "fix the door"), "Notes: fix the door")
    }
}

/// Quick Create: the loader while tickets are written, and images going with them
/// (GITKITTIE-141, GITKITTIE-143), over a real folder board.
@MainActor
final class QuickCreateFlowTests: XCTestCase {
    private var root: URL!
    private var suite: String!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gk-quick-create-\(UUID().uuidString)", isDirectory: true)
        suite = "gk-quick-create-tests-\(UUID().uuidString)"
        try write("Tasks/README.md", """
        ---
        config: board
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
        ---
        """)
        try write("Tasks/Morrow/README.md", "---\nconfig: project\nproject: Morrow\nlanes: []\n---\n")
        try write("Tasks/Morrow/1. To do/MORROW-001-fix-the-door.md", CardText.make(
            id: "MORROW-001", title: "Fix the door", project: "Morrow", status: "todo"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Tasks/Morrow/5. Done"), withIntermediateDirectories: true)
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

    private func openBoard() async throws -> AppModel {
        let app = AppModel.testing(suite: suite, keychainService: "gk-quick-create-tests")
        let repo = AddedRepo(namespace: "folder", name: "Projects", branch: "", isPrivate: true,
                             boards: [SelectedBoard(folder: "Tasks/Morrow", name: "Morrow")],
                             kind: .localFolder(path: root.path, bookmark: nil))
        app.addedRepos = [repo]
        await app.openBoard(repo, folder: "Tasks/Morrow")
        app.stopWatching()
        XCTAssertNil(app.errorMessage)
        return app
    }

    private func png() throws -> TaskImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        let data = try XCTUnwrap(TaskImage.encode(try XCTUnwrap(context.makeImage()), as: .png))
        return try XCTUnwrap(TaskImage.from(data))
    }

    private func cardFiles(_ lane: String = "1. To do") throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Tasks/Morrow/\(lane)").path).sorted()
    }

    // MARK: Loader (141)

    func testCreateAllShowsTheLoaderUntilEveryTicketIsWritten() async throws {
        let app = try await openBoard()
        app.generatedTickets = [AIGeneratedTicket(title: "Paint the fence", description: "Two coats."),
                                AIGeneratedTicket(title: "Mow the lawn", description: "")]
        XCTAssertFalse(app.isCreatingGeneratedTickets)
        let lane = try XCTUnwrap(app.quickCreateDefaultLane)

        let creating = Task { await app.createAllGeneratedTickets(in: lane) }
        var sawLoader = false
        while !sawLoader {
            if app.isCreatingGeneratedTickets { sawLoader = true; break }
            await Task.yield()
            if app.generatedTickets.isEmpty { break }
        }
        XCTAssertTrue(sawLoader, "the loader is on while the tickets are being written")
        await creating.value
        XCTAssertFalse(app.isCreatingGeneratedTickets, "and off once they are")
        XCTAssertTrue(app.generatedTickets.isEmpty)
        XCTAssertEqual(try cardFiles().count, 3)
    }

    func testPressingCreateAllAgainWhileItRunsDoesNotWriteTheTicketsTwice() async throws {
        let app = try await openBoard()
        app.generatedTickets = [AIGeneratedTicket(title: "Paint the fence", description: "")]
        let lane = try XCTUnwrap(app.quickCreateDefaultLane)
        async let first: Void = app.createAllGeneratedTickets(in: lane)
        async let second: Void = app.createAllGeneratedTickets(in: lane)
        _ = await (first, second)
        XCTAssertEqual(try cardFiles().filter { $0.contains("paint-the-fence") }.count, 1)
        XCTAssertFalse(app.isCreatingGeneratedTickets)
    }

    func testTheLoaderIsOffAgainWhenNothingCouldBeCreated() async throws {
        let app = AppModel.testing(suite: suite, keychainService: "gk-quick-create-tests")
        app.generatedTickets = [AIGeneratedTicket(title: "No board open", description: "")]
        await app.createAllGeneratedTickets()
        XCTAssertFalse(app.isCreatingGeneratedTickets)
    }

    // MARK: Images (143)

    func testImagesAddedInQuickCreateAreAttachedToEveryCreatedTask() async throws {
        let app = try await openBoard()
        var shot = try png()
        shot.annotations = [ImageAnnotation(rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3), comment: "Cut off")]
        app.generatedTickets = [AIGeneratedTicket(title: "Fix the cut-off button", description: "Seen on the sign-in screen."),
                                AIGeneratedTicket(title: "Check the other screens", description: "")]
        let lane = try XCTUnwrap(app.quickCreateDefaultLane)
        await app.createAllGeneratedTickets(in: lane, images: [shot])

        let files = try cardFiles()
        XCTAssertEqual(files.count, 3)
        for id in ["MORROW-002", "MORROW-003"] {
            let folder = root.appendingPathComponent("Tasks/Morrow/attachments/\(id)")
            let attached = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(attached.count, 1, "\(id) has the image")
        }
        let first = try String(contentsOf: root.appendingPathComponent(
            "Tasks/Morrow/1. To do/\(try XCTUnwrap(files.first { $0.contains("fix-the-cut-off") }))"), encoding: .utf8)
        XCTAssertTrue(first.contains("Seen on the sign-in screen."))
        XCTAssertTrue(first.contains("## Annotations") && first.contains("1. Cut off"), "the marks are listed as on any task made from an image")
    }

    func testWithoutImagesTicketsAreWrittenAsBefore() async throws {
        let app = try await openBoard()
        app.generatedTickets = [AIGeneratedTicket(title: "Plain ticket", description: "")]
        await app.createAllGeneratedTickets(in: try XCTUnwrap(app.quickCreateDefaultLane))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Tasks/Morrow/attachments/MORROW-002").path))
        XCTAssertEqual(try cardFiles().count, 2)
    }

    func testTheModelIsToldWhatIsInTheImagesAndMarksForOneTicketOrMany() async throws {
        let app = try await openBoard()
        var shot = try png()
        shot.annotations = [ImageAnnotation(rect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3), comment: "Save does nothing")]
        var known: [TaskImage.ID: String] = [:]

        let onDeviceResult = await ImageTaskDrafter.prompt(
            app: app, provider: .onDevice, images: [shot], pointers: "Settings screen", one: false, recognizedText: &known)
        let onDevice = try XCTUnwrap(onDeviceResult)
        XCTAssertTrue(onDevice.text.contains("you cannot see it"), "the text-only model is told it has no picture")
        XCTAssertTrue(onDevice.text.contains("Save does nothing"))
        XCTAssertTrue(onDevice.text.contains("Settings screen"))
        XCTAssertTrue(onDevice.attachments.isEmpty)
        XCTAssertNotNil(known[shot.id], "what was read out of the image is kept for the next call")

        let cloudResult = await ImageTaskDrafter.prompt(
            app: app, provider: .anthropic, images: [shot], pointers: "", one: false, recognizedText: &known)
        let cloud = try XCTUnwrap(cloudResult)
        XCTAssertEqual(cloud.attachments.count, 1, "a cloud model is sent the image itself")
        XCTAssertTrue(cloud.text.contains("Create the tickets"))
        let singleResult = await ImageTaskDrafter.prompt(
            app: app, provider: .anthropic, images: [shot], pointers: "", one: true, recognizedText: &known)
        let single = try XCTUnwrap(singleResult)
        XCTAssertTrue(single.text.contains("exactly one ticket"))
    }

    func testTextAloneStillMakesAPromptAndNothingAtAllDoesNot() async throws {
        let app = try await openBoard()
        var known: [TaskImage.ID: String] = [:]
        let textResult = await ImageTaskDrafter.prompt(
            app: app, provider: .onDevice, images: [], pointers: "Paint the fence", one: false, recognizedText: &known)
        let text = try XCTUnwrap(textResult)
        XCTAssertFalse(text.text.contains("screenshot"))
        let none = await ImageTaskDrafter.prompt(
            app: app, provider: .onDevice, images: [], pointers: "  ", one: false, recognizedText: &known)
        XCTAssertNil(none)
    }

    // MARK: Open from a lane

    func testQuickCreateOpensOnTheLaneItWasAskedFrom() async throws {
        let app = try await openBoard()
        let done = try XCTUnwrap(app.board?.config.lanes.first { $0.id == "done" })
        app.openQuickCreate(in: done)
        XCTAssertTrue(app.showQuickCreate)
        XCTAssertEqual(app.quickCreateLane?.id, "done")
        app.showQuickCreate = false
        app.openQuickCreate()
        XCTAssertNil(app.quickCreateLane)
    }

    // MARK: Editing a suggestion (154)

    func testAnEditedSuggestionReplacesOnlyThatOneAndKeepsItsPlace() async throws {
        let app = try await openBoard()
        let first = AIGeneratedTicket(title: "Paint the fence", description: "Two coats.", priority: "p1")
        let second = AIGeneratedTicket(title: "Mow the lawn", description: "")
        app.generatedTickets = [first, second]
        var edited = first
        edited.title = "  Paint the garden fence "
        edited.description = String(repeating: "A long line of detail. ", count: 40)
        XCTAssertTrue(app.updateGeneratedTicket(first, to: edited))
        XCTAssertEqual(app.generatedTickets.map(\.title), ["Paint the garden fence", "Mow the lawn"])
        XCTAssertEqual(app.generatedTickets[0].description, edited.description, "the whole text is kept, not cut")
        // An emptied title falls back to the old one; a ticket that is gone is not resurrected.
        var blank = second
        blank.title = "   "
        XCTAssertTrue(app.updateGeneratedTicket(second, to: blank))
        XCTAssertEqual(app.generatedTickets[1].title, "Mow the lawn")
        XCTAssertFalse(app.updateGeneratedTicket(first, to: edited), "the old title no longer exists")
        // What is created is the edit.
        await app.createAllGeneratedTickets(in: try XCTUnwrap(app.quickCreateDefaultLane))
        XCTAssertTrue(try cardFiles().contains { $0.contains("paint-the-garden-fence") })
    }
}

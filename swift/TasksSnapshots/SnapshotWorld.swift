import Foundation
import GitKanbanKit
import GitKittieKit

// Snapshot harness (GKT-022): the data every scene draws, shared by the Mac and iPhone snapshot
// test targets (`apps/gitkanban-macos/Tests/Snapshots`, `apps/gitkanban-ios/Snapshots`). Compiled
// into test bundles only, never into an app.
//
// The data is a real folder board, written to a temporary folder and read by the real `AppModel`
// (`openBoard`, `loadReviewInbox`, `submitDecision`): the views under test are the app's own,
// over the app's own state. The pictures in `Fixtures/` are real PNG files. Storage is a
// temporary folder and a throwaway defaults suite; nothing here touches the user's boards,
// the App Group container, the keychain or the network (every board is a local folder).

/// What to draw, read from the environment `snap` sets (`TEST_RUNNER_SNAP_*`).
struct SnapConfig {
    struct Size { let name: String; let width: Double; let height: Double }

    /// Named sizes. Mac sizes are window content sizes in points; the phone is its own screen.
    static let macSizes = [Size(name: "narrow", width: 940, height: 600),
                           Size(name: "default", width: 1040, height: 710),
                           Size(name: "wide", width: 1500, height: 900)]

    static let environment = ProcessInfo.processInfo.environment

    /// `SNAP_SCENES=review-viewer,board:...`; empty or `all` means every scene.
    static var scenes: [String] { list("SNAP_SCENES") }
    static var sizes: [String] { list("SNAP_SIZES") }
    static var appearances: [String] { list("SNAP_APPEARANCES").isEmpty ? ["dark", "light"] : list("SNAP_APPEARANCES") }
    static var out: URL {
        URL(fileURLWithPath: environment["SNAP_OUT"] ?? NSTemporaryDirectory() + "snap", isDirectory: true)
    }

    private static func list(_ key: String) -> [String] {
        (environment[key] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0 != "all" }
    }

    /// Whether `scene` (optionally `scene:variant`) was asked for.
    static func wants(_ scene: String, variant: String? = nil) -> Bool {
        let asked = scenes
        if asked.isEmpty { return true }
        return asked.contains(scene) || (variant.map { asked.contains("\(scene):\($0)") } ?? false)
    }

    static func wants(size: String) -> Bool { sizes.isEmpty || sizes.contains(size) }

    static func file(_ scene: String, _ variant: String?, _ size: String, _ appearance: String) -> URL {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let name = [scene, variant, size, appearance].compactMap { $0 }.joined(separator: "_")
        return out.appendingPathComponent(name + ".png")
    }
}

@MainActor
final class SnapWorld {
    let suite = "gk-snap-\(UUID().uuidString)"
    let root: URL
    let storage: URL
    let model: AppModel

    /// The `Fixtures/` folder next to this file (the checked-in PNGs).
    static var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures", isDirectory: true)
    }

    var repo: AddedRepo {
        AddedRepo(namespace: "folder", name: "Projects", branch: "", isPrivate: true,
                  boards: [SelectedBoard(folder: "Tasks/Pets", name: "Pets"),
                           SelectedBoard(folder: "Tasks/Farm", name: "Farm"),
                           SelectedBoard(folder: "Tasks/Morrow", name: "Morrow")],
                  kind: .localFolder(path: root.path, bookmark: nil))
    }

    /// Builds the folder board and an `AppModel` over it, the Pets board open, reviews loaded,
    /// two answers chosen and not sent (a request with more than one thing to answer holds them).
    static func make() async throws -> SnapWorld {
        let world = try SnapWorld()
        try world.seed()
        await world.open()
        return world
    }

    private init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite + "-board", isDirectory: true)
        storage = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        model = AppModel(appGroup: suite, keychainService: suite, migratesLegacyStorage: false, storageDirectory: storage)
        // The simulator has no user name to match the board's users with; say who the reviewer is.
        model.serverLogin = "sil"
    }

    func cleanup() {
        let defaults = UserDefaults(suiteName: suite)
        defaults?.removePersistentDomain(forName: suite)
        defaults?.synchronize()
        let preferences = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Preferences/\(suite).plist")
        try? FileManager.default.removeItem(at: preferences)
        try? FileManager.default.removeItem(at: storage)
        try? FileManager.default.removeItem(at: root)
    }

    /// A throwaway defaults suite for `@AppStorage` (`.defaultAppStorage`), so a scene sets the
    /// remembered comparison mode and panel without writing the real app's preferences.
    func defaults(_ values: [String: Any] = [:]) -> UserDefaults {
        let name = suite + "-scene"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        for (key, value) in values { defaults.set(value, forKey: key) }
        return defaults
    }

    func removeSceneDefaults() {
        UserDefaults(suiteName: suite + "-scene")?.removePersistentDomain(forName: suite + "-scene")
        let preferences = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Preferences/\(suite)-scene.plist")
        try? FileManager.default.removeItem(at: preferences)
    }

    // MARK: Open

    private func open() async {
        model.addedRepos = [repo]
        await model.openBoard(repo, folder: "Tasks/Pets")
        await model.loadReviewInbox()
        model.isRestoring = false
        if let site = request("PETS-1-site") {
            // Chosen, not sent: "Changes requested · not sent" and "Accepted · not sent" pills.
            if let long = site.items.first(where: { $0.id == Self.longItem }) {
                await model.submitDecision(site, item: long, status: .changesRequested,
                                           comment: "The button label is cut off on the small phone. Please make it wrap or shorten it.")
            }
            if let fresh = request("PETS-1-site"), let settings = fresh.items.first(where: { $0.id == "settings-panel" }) {
                await model.submitDecision(fresh, item: settings, status: .approved)
            }
        }
    }

    /// Opens the Pets board again (after a scene closed it).
    func reopenPets() async {
        await model.openBoard(repo, folder: "Tasks/Pets")
        await model.loadReviewInbox()
        model.isRestoring = false
    }

    static let longItem = "welcome-screen-with-a-really-long-descriptive-item-name-for-the-small-phone-v2"

    func request(_ id: String) -> ReviewRequest? {
        model.reviewInbox.flatMap(\.requests).first { $0.id == id }
    }

    // MARK: Seed

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func copyPicture(_ name: String, to folder: String, as target: String? = nil) throws {
        let destination = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = destination.appendingPathComponent(target ?? name + ".png")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: Self.fixtures.appendingPathComponent(name + ".png"), to: file)
    }

    private func seed() throws {
        try write("Tasks/README.md", """
        ---
        config: board
        lanes:
          - { id: todo, name: To do, folder: "1. To do", status: todo }
          - { id: in-progress, name: In Progress, folder: "2. In Progress", status: in-progress }
          - { id: in-review, name: In Review, folder: "3. In Review", status: in-review }
          - { id: testing, name: Testing, folder: "4. Testing", status: testing }
          - { id: done, name: Done, folder: "5. Done", status: done, terminal: true }
        users:
          - { id: sil, name: Sil, kind: human, github: sil }
          - { id: herma, name: Herma, kind: human }
          - { id: claude, name: Claude, kind: agent }
        types: [fix, feature, accessibility, performance, chore]
        priorities:
          - { id: P0, name: Blocker }
          - { id: P1, name: High }
          - { id: P2, name: Normal }
          - { id: P3, name: Low }
        ---
        """)
        try write("Tasks/Pets/README.md", "---\nconfig: project\nproject: Pets\nlanes: []\n---\n")

        // Cards: (id, title, lane folder, status, priority, type, assignee)
        let cards: [(String, String, String, String, String, String, String)] = [
            ("PETS-1", "Site onboarding", "3. In Review", "in-review", "P1", "feature", "claude"),
            ("PETS-2", "Badge for the store page", "3. In Review", "in-review", "P2", "feature", "herma"),
            ("PETS-3", "Onboarding page works on a small phone with a very long title that wraps", "3. In Review", "in-review", "P1", "accessibility", "claude"),
            ("PETS-4", "Store copy", "1. To do", "todo", "P2", "chore", "sil"),
            ("PETS-5", "Which l fits the wordmark?", "1. To do", "todo", "P3", "feature", ""),
            ("PETS-6", "Crash when a pet has no name", "1. To do", "todo", "P0", "fix", "claude"),
            ("PETS-7", "Dark mode for the settings panel", "1. To do", "todo", "P2", "feature", "herma"),
            ("PETS-8", "Faster board loading", "2. In Progress", "in-progress", "P1", "performance", "claude"),
            ("PETS-9", "Sync indicator in the toolbar", "2. In Progress", "in-progress", "P2", "feature", "sil"),
            ("PETS-10", "Release notes for 1.4", "2. In Progress", "in-progress", "P3", "chore", "herma"),
            ("PETS-11", "Check the share extension on iPad", "4. Testing", "testing", "P2", "chore", "sil"),
            ("PETS-12", "Contrast of the pills", "4. Testing", "testing", "P1", "accessibility", "claude"),
            ("PETS-13", "Keyboard shortcuts", "5. Done", "done", "P3", "feature", "sil"),
            ("PETS-14", "Fix the empty lane message", "5. Done", "done", "P3", "fix", "herma"),
            ("PETS-15", "Move cards between boards", "5. Done", "done", "P2", "feature", "claude"),
        ]
        for lane in ["1. To do", "2. In Progress", "3. In Review", "4. Testing", "5. Done"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Tasks/Pets/\(lane)"), withIntermediateDirectories: true)
        }
        for (index, card) in cards.enumerated() {
            let (id, title, lane, status, priority, type, assignee) = card
            let claimed = status == "in-progress" || status == "in-review"
            try write("Tasks/Pets/\(lane)/\(id).md", """
            ---
            id: \(id)
            title: "\(title)"
            project: Pets
            status: \(status)
            priority: \(priority)
            type: \(type)
            assignee: \(assignee.isEmpty ? "null" : assignee)
            order: \(index + 1)
            created_at: 2026-11-2\(index % 9)T09:00:00Z
            updated_at: 2026-12-0\(1 + index % 6)T09:00:00Z
            picked_up_by: \(claimed ? "claude" : "null")
            claim_expires_at: \(claimed ? "2099-01-01T00:00:00Z" : "null")
            ---

            # \(title)

            Some words about this task, so the card has a body to show.

            ## Activity log

            - 2026-12-01T09:00:00Z — `claude` created the task.
            """)
        }

        for project in ["Farm", "Morrow"] {
            try write("Tasks/\(project)/README.md", "---\nconfig: project\nproject: \(project)\nlanes: []\n---\n")
            for lane in ["1. To do", "5. Done"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("Tasks/\(project)/\(lane)"), withIntermediateDirectories: true)
            }
            try write("Tasks/\(project)/1. To do/\(project.uppercased())-1.md", """
            ---
            id: \(project.uppercased())-1
            title: First task
            project: \(project)
            status: todo
            order: 1
            ---

            # First task
            """)
        }

        // Review requests (Pets).
        let site = "Tasks/Pets/review/PETS-1-site"
        for name in ["hero", "hero-v1", "badge", "badge-v1", "settings-panel", "settings-panel-v1", "phone-home"] {
            try copyPicture(name, to: site)
        }
        try copyPicture("welcome-screen", to: site, as: "\(Self.longItem).png")
        try copyPicture("welcome-screen-v1", to: site, as: "welcome-screen-v1.png")
        try write("\(site)/review.md", """
        ---
        config: review
        id: PETS-1-site
        card: PETS-1
        title: Site onboarding, round 1
        question: Does the new onboarding read well, and does the badge stand out enough? Approve each file or tell me what to change.
        requested_by: claude
        requested_at: 2026-12-05T10:00:00Z
        on_accept: { to: testing }
        on_changes: { to: in-progress, comment: true }
        comments:
          - { by: sil, at: "2026-12-05T10:40:00Z", text: "Across all of these: use the rounder corner radius from the new icon set." }
        items:
          - { id: hero, file: hero.png, before: hero-v1.png, status: approved, decided_by: sil, decided_at: "2026-12-05T10:30:00Z", comments: [{ by: sil, at: "2026-12-05T10:31:00Z", text: "Good. Keep this crop for the store page too." }] }
          - { id: badge, file: badge.png, before: badge-v1.png, status: pending, note: "The badge is greener now and has a ring around the download button." }
          - { id: \(Self.longItem), file: \(Self.longItem).png, before: welcome-screen-v1.png, status: pending, note: "Phone version of the welcome screen." }
          - { id: settings-panel, file: settings-panel.png, before: settings-panel-v1.png, status: pending }
          - { id: phone-home, file: phone-home.png, status: pending }
        ---

        ## Notes

        - The **hero** is unchanged from round 0.
        - The badge colour follows the new brand palette.
        """)

        let long = "Tasks/Pets/review/PETS-3-flow"
        try copyPicture("hero", to: long, as: "empty-state-first-launch.png")
        try copyPicture("badge", to: long, as: "empty-state-after-first-pet-added-to-the-household.png")
        try write("\(long)/review.md", """
        ---
        config: review
        id: PETS-3-flow
        card: PETS-3
        title: Redesign of the onboarding flow with the new empty states and the dark mode variants of every single screen
        requested_by: claude
        requested_at: 2026-12-06T09:00:00Z
        due: 2026-12-09
        items:
          - { id: empty-state-first-launch, file: empty-state-first-launch.png, status: pending }
          - { id: empty-state-after-first-pet-added-to-the-household, file: empty-state-after-first-pet-added-to-the-household.png, status: changes-requested, decided_by: sil, decided_at: "2026-12-06T09:30:00Z" }
        ---
        """)

        let copy = "Tasks/Pets/review/PETS-4-copy"
        try copyPicture("phone-home", to: copy, as: "copy.png")
        try write("\(copy)/review.md", """
        ---
        config: review
        id: PETS-4-copy
        card: PETS-4
        title: Copy for the store
        requested_by: claude
        requested_at: 2026-12-04T12:00:00Z
        items:
          - { id: copy, file: copy.png, status: approved, decided_by: sil, decided_at: "2026-12-04T13:00:00Z" }
        ---
        """)
        // A text file to review (ReviewDocumentView): one remark and one edit already sent.
        let plan = "Tasks/Pets/review/PETS-5-plan"
        let planText = """
        # Feeding reminders

        Remind the household when a pet has not been fed by its usual time.
        The reminder goes to whoever fed it last.

        ## Steps

        - Store each pet's usual feeding times.
        - Check every 15 minutes.
        - Send one notification, never more than one an hour.

        ## Later

        Add a weekly summary of who fed which pet.
        """
        try write("\(plan)/plan.md", planText)
        try write("\(plan)/annotations/plan-1.md", ReviewDocument.applying([1: "Remind the household when a pet has not been fed within 30 minutes of its usual time."], to: planText))
        try write("\(plan)/review.md", """
        ---
        config: review
        id: PETS-5-plan
        card: PETS-5
        title: Plan for feeding reminders
        requested_by: claude
        requested_at: 2026-12-07T08:00:00Z
        items:
          - id: plan
            file: plan.md
            status: pending
            comments:
              - by: sil
                at: "2026-12-07T09:00:00Z"
                text: "> Send one notification, never more than one an hour.\\n\\nOne an hour is too many at night."
              - by: sil
                at: "2026-12-07T09:01:00Z"
                image: annotations/plan-1.md
                text: "Suggested edits to plan.md (1 change); the whole edited file is annotations/plan-1.md."
        ---
        """)

        let farm = "Tasks/Farm/review/FARM-2-barn"
        try copyPicture("badge", to: farm, as: "red.png")
        try write("\(farm)/review.md", """
        ---
        config: review
        id: FARM-2-barn
        title: Barn colours
        requested_by: claude
        requested_at: 2026-12-03T12:00:00Z
        items:
          - { id: red, file: red.png, status: pending }
        ---
        """)
    }
}

import Foundation
import GitKittieKit
import Testing
@testable import GitKanbanKit

struct TaskFilterTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gk-filter-\(UUID().uuidString)", isDirectory: true)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }
    /// Monday 2026-12-07 noon.
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 12))! }

    private static func card(_ id: String, _ title: String, status: String = "todo", priority: String? = nil, due: String? = nil,
                             assignee: String? = nil, tags: [String] = [], type: String? = nil,
                             updated: String = "2026-12-01T10:00:00Z", extra: [String] = []) -> Data {
        var lines = ["---", "id: \(id)", "title: \(title)", "status: \(status)", "updated_at: \(updated)"]
        if let priority { lines.append("priority: \(priority)") }
        if let due { lines.append("due: \(due)") }
        if let assignee { lines.append("assignee: \(assignee)") }
        if let type { lines.append("type: \(type)") }
        if !tags.isEmpty { lines.append("tags: [\(tags.joined(separator: ", "))]") }
        lines += extra
        lines += ["---", "", "Body of \(title) mentions pelican", ""]
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// A store with a small board of tasks, read back as the filter sees it.
    private func snapshot(_ store: TaskStore, query: String = "") async -> TaskFilterSnapshot {
        let cards = await store.allCards()
        var context = TaskFilterContext(now: now, calendar: calendar, handles: ["sil"], boardNames: ["r|Board": "Board"])
        if !query.isEmpty { context.textMatches = Set(await store.search(query).map { TaskKey.card($0) }) }
        return TaskFilterSnapshot(cards: cards, context: context)
    }

    private func seeded() async -> TaskStore {
        let store = TaskStore(url: directory.appendingPathComponent("tasks.sqlite"))
        func put(_ lane: String, _ id: String, _ data: Data) async { await store.storeFile(repo: "r", path: "Board/\(lane)/\(id).md", data: data) }
        await put("Todo", "A-1", Self.card("A-1", "Late fix", priority: "high", due: "2026-12-01", assignee: "sil", tags: ["ios"], type: "bug"))
        await put("Todo", "A-2", Self.card("A-2", "Plan week", priority: "low", due: "2026-12-09", assignee: "agent-x", tags: ["mac"], type: "feature",
                                           extra: ["picked_up_by: agent-x", "claim_expires_at: 2026-12-08T10:00:00Z", "severity: minor"]))
        await put("Doing", "A-3", Self.card("A-3", "Ship it", status: "in-progress", priority: "critical", due: "2026-12-07", updated: "2026-12-07T09:00:00Z",
                                            extra: ["blocked: true", "severity: major"]))
        await put("Done", "A-4", Self.card("A-4", "Old thing", status: "done", priority: "high", due: "2026-11-01", assignee: "sil"))
        await put("Todo", "A-5", Self.card("A-5", "Undated", tags: ["ios", "mac"], extra: ["severity: major"]))
        return store
    }

    private func ids(_ snap: TaskFilterSnapshot, _ filter: TaskFilter) -> [String] { snap.groups(filter).flatMap(\.cards).map(\.id) }

    @Test func storeKeepsTypeClaimAndBoardFieldsAndNotTheBody() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let snap = await snapshot(await seeded())
        let claimed = try #require(snap.cards.first { $0.id == "A-2" })
        #expect(claimed.type == "feature" && claimed.fields["picked_up_by"] == "agent-x" && claimed.fields["severity"] == "minor")
        #expect(claimed.fields["body"] == nil)
        #expect(TaskFilterEngine.enumerationFields(snap.cards) == ["severity"])
    }

    @Test func openOnlyHidesDoneAndEachFacetNarrows() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let snap = await snapshot(await seeded())
        var filter = TaskFilter()
        #expect(Set(ids(snap, filter)) == ["A-1", "A-2", "A-3", "A-5"])
        filter.openOnly = false
        #expect(ids(snap, filter).count == 5)
        filter = TaskFilter(); filter.assignees = [TaskFilter.me]
        #expect(ids(snap, filter) == ["A-1"])
        filter.assignees = [TaskFilter.unassigned]
        #expect(Set(ids(snap, filter)) == ["A-3", "A-5"])
        filter = TaskFilter(); filter.priorities = ["high", "critical"]
        #expect(Set(ids(snap, filter)) == ["A-1", "A-3"])
        filter = TaskFilter(); filter.types = ["bug"]; #expect(ids(snap, filter) == ["A-1"])
        filter = TaskFilter(); filter.labels = ["IOS"]; #expect(Set(ids(snap, filter)) == ["A-1", "A-5"])
        filter = TaskFilter(); filter.lanes = ["Doing"]; #expect(ids(snap, filter) == ["A-3"])
        filter = TaskFilter(); filter.fields = ["severity": ["major"]]; #expect(Set(ids(snap, filter)) == ["A-3", "A-5"])
        filter = TaskFilter(); filter.boards = ["r|Other"]; #expect(ids(snap, filter).isEmpty)
    }

    @Test func dueUpdatedClaimedBlockedAndReviewFilters() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        var snap = await snapshot(await seeded())
        var filter = TaskFilter(); filter.due = .overdue; #expect(ids(snap, filter) == ["A-1"])
        filter.due = .today; #expect(ids(snap, filter) == ["A-3"])
        filter.due = .thisWeek; #expect(Set(ids(snap, filter)) == ["A-2", "A-3"])
        filter.due = DueFilter.none; #expect(ids(snap, filter) == ["A-5"])
        filter.due = .range; filter.dueFrom = "2026-12-08"; filter.dueTo = "2026-12-31"; #expect(ids(snap, filter) == ["A-2"])
        filter = TaskFilter(); filter.updated = .today; #expect(ids(snap, filter) == ["A-3"])
        filter = TaskFilter(); filter.claimed = true; #expect(ids(snap, filter) == ["A-2"])
        filter = TaskFilter(); filter.claimedBy = ["agent-x"]; #expect(ids(snap, filter) == ["A-2"])
        filter = TaskFilter(); filter.blocked = true; #expect(ids(snap, filter) == ["A-3"])
        // A claim that ran out no longer counts.
        snap.context.now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20))!
        filter = TaskFilter(); filter.claimed = true; #expect(ids(snap, filter).isEmpty)
        snap.context.openReviews = ["r|Board|A-5"]
        filter = TaskFilter(); filter.hasOpenReview = true; #expect(ids(snap, filter) == ["A-5"])
    }

    @Test func textSearchUsesTheIndexAndTheTitle() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await seeded()
        var filter = TaskFilter(); filter.query = "pelican"
        #expect(ids(await snapshot(store, query: "pelican"), filter).count == 4, "found by body text, done one hidden")
        filter.query = "ship"
        #expect(ids(await snapshot(store, query: "ship"), filter) == ["A-3"])
    }

    @Test func sortAndGroup() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let snap = await snapshot(await seeded())
        var filter = TaskFilter(); filter.group = .none
        #expect(ids(snap, filter) == ["A-3", "A-1", "A-2", "A-5"], "priority: critical, high, low, none")
        filter.sort = .due; #expect(ids(snap, filter) == ["A-1", "A-3", "A-2", "A-5"])
        filter.sort = .updated; #expect(ids(snap, filter).first == "A-3")
        filter.sort = .priority; filter.group = .lane
        #expect(snap.groups(filter).map(\.title) == ["Doing", "Todo"])
        filter.group = .assignee
        #expect(snap.groups(filter).map(\.title) == ["Me", "agent-x", "Unassigned"])
        filter.group = .priority
        #expect(snap.groups(filter).map(\.title) == ["Critical", "High", "Low", "No priority"])
        filter.group = .board
        #expect(snap.groups(filter).map(\.title) == ["Board"])
    }

    @Test func countsIgnoreTheirOwnFacet() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let snap = await snapshot(await seeded())
        var filter = TaskFilter(); filter.priorities = ["high"]
        let values = TaskFilterEngine.facetValues(.priority, snap.cards, filter, snap.context)
        #expect(values.map(\.value) == ["critical", "high", "low", ""])
        #expect(values.first { $0.value == "high" }?.count == 1)
        let labels = TaskFilterEngine.facetValues(.label, snap.cards, filter, snap.context)
        #expect(labels.first { $0.value == "ios" }?.count == 1, "labels are counted among the high priority tasks")
    }

    @Test func savedFiltersAndCurrentFilterSurviveRelaunch() throws {
        let suite = "gk-filter-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = TaskFilterStorage(defaults: defaults)
        var filter = TaskFilter(); filter.assignees = [TaskFilter.me]; filter.due = .overdue; filter.sort = .due; filter.group = .none
        filter.fields = ["severity": ["major"]]
        storage.save(filter, named: " Mine, late ")
        storage.save(TaskFilter(), named: "Everything")
        storage.setCurrent(filter)
        // A new storage over the same defaults is the next launch.
        let next = TaskFilterStorage(defaults: defaults)
        #expect(next.saved().map(\.name) == ["Mine, late", "Everything"])
        #expect(next.saved().first?.filter == filter && next.current() == filter)
        // Saving under an existing name replaces it.
        next.save(TaskFilter(), named: "mine, LATE")
        #expect(next.saved().count == 2 && next.saved().first?.filter == TaskFilter())
        let id = try #require(next.saved().first?.id)
        #expect(next.remove(id).map(\.name) == ["Everything"])
        // An older build's JSON, with keys missing, still opens.
        defaults.set(Data(#"{"query":"x"}"#.utf8), forKey: TaskFilterStorage.currentKey)
        #expect(next.current().query == "x" && next.current().openOnly)
    }
}

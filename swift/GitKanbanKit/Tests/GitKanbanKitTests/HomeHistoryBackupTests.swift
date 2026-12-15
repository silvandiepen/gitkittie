import GitKittieKit
import XCTest
@testable import GitKanbanKit

/// GKT-018: history lines, Home bucketing, export/import and backup retention.
final class HomeHistoryBackupTests: XCTestCase {
    private func calendar(_ zone: String = "UTC", firstWeekday: Int = 2) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        c.firstWeekday = firstWeekday
        c.minimumDaysInFirstWeek = 4
        return c
    }
    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    private func card(_ id: String, status: String = "todo", due: String? = nil, assignee: String? = nil, updated: String? = nil, lane: String = "1. To do") -> StoredCard {
        StoredCard(repo: "o/r", path: "b/\(lane)/\(id).md", board: "b", lane: lane, id: id, title: id, status: status, assignee: assignee,
                   priority: nil, due: due, labels: [], updatedAt: updated, pending: false)
    }

    // MARK: History

    func testHistoryLinesFormatGroupAndInterleaveComments() {
        let lanes = [Lane(id: "todo", name: "To do", folder: "1. To do", status: "todo"),
                     Lane(id: "doing", name: "In Progress", folder: "2. In Progress", status: "in-progress")]
        let t1 = date("2026-12-06T10:00:00Z"), t2 = date("2026-12-07T09:00:00Z")
        let changes = [
            CardHistoryEntry(cardID: "A-1", field: "lane", old: "1. To do", new: "2. In Progress", at: t1, who: "sil", origin: "local"),
            CardHistoryEntry(cardID: "A-1", field: "status", old: "todo", new: "in-progress", at: t1, who: "sil", origin: "local"),
            CardHistoryEntry(cardID: "A-1", field: "order", old: "a", new: "b", at: t1, who: "sil", origin: "local"),
            CardHistoryEntry(cardID: "A-1", field: "priority", old: "P2", new: "P1", at: t2, who: nil, origin: "git"),
            CardHistoryEntry(cardID: "A-1", field: "due", old: nil, new: "2026-12-12", at: t2, who: "sil", origin: "local"),
            CardHistoryEntry(cardID: "A-1", field: "body", old: "Text", new: "Text\n\n## Activity log\n\n- 2026-12-07T09:30:00Z — `sil` hi", at: t2, who: "sil", origin: "local"),
        ]
        let log = CardActivity.entries(in: "## Activity log\n\n- 2026-12-07T09:30:00Z — `sil` hi")
        let lines = CardHistoryTimeline.lines(changes: changes, activity: log, lanes: lanes)
        XCTAssertEqual(lines.map(\.summary), ["hi", "Due set: Dec 12, 2026", "Priority: P2 → P1", "To do → In Progress"])
        XCTAssertNil(lines[2].who)
        XCTAssertEqual(lines[3].who, "sil")
        let days = CardHistoryTimeline.grouped(lines, calendar: calendar())
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(days[0].lines.count, 3)
        XCTAssertEqual(CardHistoryTimeline.dayTitle(days[0].day, now: date("2026-12-07T20:00:00Z"), calendar: calendar()), "Today")
        XCTAssertEqual(CardHistoryTimeline.dayTitle(days[1].day, now: date("2026-12-07T20:00:00Z"), calendar: calendar()), "Yesterday")
    }

    func testFolderWithoutLaneConfigLosesItsNumber() {
        XCTAssertEqual(CardHistoryTimeline.laneName("3. In Review", []), "In Review")
        XCTAssertEqual(CardHistoryTimeline.laneName("done", []), "done")
    }

    func testEditedDescriptionAndClearedFieldRead() {
        let at = date("2026-12-07T09:00:00Z")
        let lines = CardHistoryTimeline.lines(changes: [
            CardHistoryEntry(cardID: "A", field: "body", old: "a", new: "b", at: at, who: "x", origin: "local"),
            CardHistoryEntry(cardID: "A", field: "assignee", old: "sil", new: nil, at: at, who: "x", origin: "local"),
        ], activity: [])
        XCTAssertEqual(Set(lines.map(\.summary)), ["Description edited", "Assignee cleared"])
    }

    // MARK: Home

    func testOverdueBoundaryIsTheStartOfTodayInTheCalendarsZone() {
        // 23:30 UTC on Dec 6 is already Dec 7 in Amsterdam (UTC+1).
        let now = date("2026-12-06T23:30:00Z")
        let cards = [card("D6", due: "2026-12-06"), card("D7", due: "2026-12-07")]
        let utc = HomeBucketing.sections(cards, now: now, calendar: calendar("UTC"))
        XCTAssertEqual(utc.dueThisWeek.map(\.card.id), ["D6"])   // today in UTC
        XCTAssertEqual(utc.overdue.map(\.card.id), [])
        let ams = HomeBucketing.sections(cards, now: now, calendar: calendar("Europe/Amsterdam"))
        XCTAssertEqual(ams.overdue.map(\.card.id), ["D6"])
        XCTAssertEqual(ams.dueThisWeek.map(\.card.id), ["D7"])
        XCTAssertEqual(ams.overdue.first?.daysLate, 1)
    }

    func testDueThisWeekEndsWhereTheLocalesWeekEnds() {
        // Wednesday Dec 9 2026. Monday-first week ends Sun Dec 13; Sunday-first ends Sat Dec 12.
        let now = date("2026-12-09T12:00:00Z")
        let cards = [card("Sat", due: "2026-12-12"), card("Sun", due: "2026-12-13"), card("Mon", due: "2026-12-14")]
        let monday = HomeBucketing.sections(cards, now: now, calendar: calendar(firstWeekday: 2))
        XCTAssertEqual(monday.dueThisWeek.map(\.card.id), ["Sat", "Sun"])
        let sunday = HomeBucketing.sections(cards, now: now, calendar: calendar(firstWeekday: 1))
        XCTAssertEqual(sunday.dueThisWeek.map(\.card.id), ["Sat"])
    }

    func testFinishedTasksAreNeverOverdueAndTimedDuesUseTheDay() {
        let now = date("2026-12-09T12:00:00Z")
        let cards = [card("old", status: "done", due: "2026-12-01"), card("timed", due: "2026-12-08T23:00:00Z"), card("none")]
        let s = HomeBucketing.sections(cards, now: now, calendar: calendar())
        XCTAssertEqual(s.overdue.map(\.card.id), ["timed"])
    }

    func testInProgressPutsYoursFirstAndMatchesHandles() {
        let now = date("2026-12-09T12:00:00Z")
        let cards = [card("a", status: "in-progress", assignee: "someone", updated: "2026-12-09T10:00:00Z"),
                     card("b", status: "in_progress", assignee: "@Sil", updated: "2026-12-01T10:00:00Z"),
                     card("c", status: "done", assignee: "sil")]
        let s = HomeBucketing.sections(cards, now: now, calendar: calendar(), handles: ["sil"])
        XCTAssertEqual(s.inProgress.map(\.card.id), ["b", "a"])
        XCTAssertEqual(s.inProgress.map(\.isMine), [true, false])
        XCTAssertEqual(s.recentlyChanged.map(\.card.id), ["a"])
    }

    // MARK: Export, import

    private func file() -> BoardExportFile {
        BoardExportFile(boards: [ExportedBoard(repo: "o/r", folder: "b", name: "B", cards: [
            ExportedCard(id: "A-1", title: "One", status: "todo", lane: "1. To do", file: "A-1.md", text: "---\nid: A-1\nweird_key: keep me\n---\nBody\n"),
            ExportedCard(id: "A-2", title: "Two", status: "todo", lane: "1. To do", file: "A-2.md", text: "---\nid: A-2\n---\n"),
            ExportedCard(id: "A-3", title: "Three", status: "done", lane: "9. Gone", file: "A-3.md", text: "---\nid: A-3\n---\n"),
        ])], at: date("2026-12-07T10:00:00Z"))
    }

    func testExportRoundTripKeepsEveryByte() throws {
        let data = try file().encoded()
        let back = try BoardExportFile.decode(data)
        XCTAssertEqual(back, file())
        XCTAssertEqual(back.boards[0].cards[0].text, "---\nid: A-1\nweird_key: keep me\n---\nBody\n")
        XCTAssertThrowsError(try BoardExportFile.decode(Data("{\"a\":1}".utf8)))
        var newer = back; newer.version = 99
        XCTAssertThrowsError(try BoardExportFile.decode(try newer.encoded())) { XCTAssertEqual($0 as? BoardExportError, .newerVersion(99)) }
    }

    func testImportPlanMergesByIdAndNeverOverwritesBeforeAsked() {
        let lanes = [Lane(id: "todo", name: "To do", folder: "1. To do", status: "todo"), Lane(id: "done", name: "Done", folder: "3. Done", status: "done", terminal: true)]
        let target = ImportTarget(repo: "o/r", folder: "b", lanes: lanes,
                                  existing: ["A-1": .init(path: "b/1. To do/A-1.md", text: "---\nid: A-1\nweird_key: keep me\n---\nBody\n\n"),
                                             "A-2": .init(path: "b/3. Done/A-2.md", text: "---\nid: A-2\nchanged: yes\n---\n")],
                                  usedPaths: ["b/1. To do/A-1.md", "b/3. Done/A-2.md"])
        let plan = BoardImportPlanner.plan(file(), targets: [target])
        XCTAssertEqual(plan.items.map(\.action), [.identical, .differs, .create])
        // A-3 has no "9. Gone" lane: matched by status to Done.
        XCTAssertEqual(plan.items[2].laneFolder, "3. Done")
        XCTAssertEqual(plan.summary(), "1 new · 1 differ (kept) · 1 unchanged")
        XCTAssertEqual(plan.toWrite(replacing: false).map(\.card.id), ["A-3"])
        XCTAssertEqual(plan.toWrite(replacing: true).map(\.card.id), ["A-2", "A-3"])
        XCTAssertEqual(BoardImportPlanner.path(of: plan.items[1]), "b/3. Done/A-2.md")
        XCTAssertEqual(BoardImportPlanner.path(of: plan.items[2]), "b/3. Done/A-3.md")
    }

    func testImportSkipsTakenNamesAndUnknownBoards() {
        let lanes = [Lane(id: "todo", name: "To do", folder: "1. To do", status: "todo")]
        let target = ImportTarget(repo: "o/r", folder: "b", lanes: lanes, existing: [:], usedPaths: ["b/1. To do/A-2.md"])
        let plan = BoardImportPlanner.plan(file(), targets: [target])
        XCTAssertEqual(plan.items.map(\.action), [.create, .nameTaken, .noLane])
        let other = BoardImportPlanner.plan(file(), targets: [])
        XCTAssertEqual(other.unmatchedBoards, ["B"])
        XCTAssertEqual(BoardImportPlanner.plan(file(), targets: [], fallback: target).items.count, 3)
    }

    // MARK: Backup

    func testBackupKeepsTheNewestFourteenAndWritesOncePerDay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cal = calendar()
        let start = date("2026-11-01T12:00:00Z")
        XCTAssertTrue(BoardBackup.isDue(in: folder, now: start, calendar: cal))
        for day in 0..<20 {
            try BoardBackup.write(file(), to: folder, now: start.addingTimeInterval(Double(day) * 86_400), calendar: cal)
        }
        let kept = BoardBackup.existing(in: folder).map(\.lastPathComponent)
        XCTAssertEqual(kept.count, 14)
        XCTAssertEqual(kept.first, "tasks-backup-2026-11-20.json")
        XCTAssertEqual(kept.last, "tasks-backup-2026-11-07.json")
        XCTAssertFalse(BoardBackup.isDue(in: folder, now: start.addingTimeInterval(19 * 86_400), calendar: cal))
        XCTAssertTrue(BoardBackup.isDue(in: folder, now: start.addingTimeInterval(20 * 86_400), calendar: cal))
        // Other files in the folder are left alone.
        try Data().write(to: folder.appendingPathComponent("notes.txt"))
        BoardBackup.prune(folder, keep: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.txt").path))
        XCTAssertEqual(BoardBackup.existing(in: folder).count, 1)
    }
}

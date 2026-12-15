import GitKittieKit
import TasksAgentTools
import XCTest
@testable import GitKanbanKit

/// GKT-017: lane shortcuts, the command bar's matcher, board themes, agents archive.
final class CommandBarAndShortcutTests: XCTestCase {
    private func lane(_ id: String, status: String? = nil, terminal: Bool? = nil, backlog: Bool? = nil, folder: String? = nil) -> Lane {
        Lane(id: id, name: id.capitalized, folder: folder ?? id, status: status ?? id, terminal: terminal, backlog: backlog)
    }

    // MARK: Done lane

    func testTheDoneLaneIsTheOneWithStatusDoneElseTheFirstTerminalLane() {
        XCTAssertEqual(LaneSwipe.doneLane(in: [lane("todo"), lane("doing"), lane("done")])?.id, "done")
        XCTAssertEqual(LaneSwipe.doneLane(in: [lane("todo"), lane("won", terminal: true), lane("done", terminal: true)])?.id, "done")
        XCTAssertEqual(LaneSwipe.doneLane(in: [lane("todo"), lane("shipped", terminal: true), lane("lost", terminal: true)])?.id, "shipped")
        XCTAssertNil(LaneSwipe.doneLane(in: [lane("todo"), lane("doing")]))
        // A backlog lane or the uncategorised pseudo-lane is never the end of the line.
        XCTAssertNil(LaneSwipe.doneLane(in: [lane("todo"), lane("backlog", status: "done", backlog: true), lane("_u", folder: "")]))
    }

    // MARK: Search

    private let cards = [
        SearchableCard(cardID: "GKT-12", title: "Café menu redesign", body: "Use the new espresso photos", fields: ["design", "sil"], laneName: "To do", boardName: "GitKittie"),
        SearchableCard(cardID: "GKT-120", title: "Release notes", body: "Mention the café menu", fields: ["docs"], laneName: "Done", boardName: "GitKittie"),
        SearchableCard(cardID: "ARV-3", title: "Fix login", body: "", fields: ["bug", "urgent"], laneName: "In Progress", boardName: "Arvik"),
    ]

    func testWordsMatchInAnyOrderAndIgnoreCaseAndAccents() {
        let search = InMemoryCommandSearch(cards: cards)
        XCTAssertEqual(search.search("redesign menu").map(\.card.cardID), ["GKT-12"])
        XCTAssertEqual(search.search("menu redesign").first?.card.cardID, "GKT-12")
        XCTAssertEqual(search.search("CAFE").first?.card.cardID, "GKT-12", "diacritics fold")
        XCTAssertEqual(search.search("café").map(\.card.cardID).sorted(), ["GKT-12", "GKT-120"])
        XCTAssertEqual(search.search("urgent bug").map(\.card.cardID), ["ARV-3"], "labels")
        XCTAssertEqual(search.search("arvik progress").map(\.card.cardID), ["ARV-3"], "board and lane")
        XCTAssertTrue(search.search("redesign zebra").isEmpty, "every word has to match")
        XCTAssertTrue(search.search("   ").isEmpty)
    }

    func testAnIdRanksFirstAndTheExactIdBeforeALongerOne() {
        let search = InMemoryCommandSearch(cards: cards)
        XCTAssertEqual(search.search("gkt-12").map(\.card.cardID), ["GKT-12", "GKT-120"])
        XCTAssertEqual(search.search("GKT-120").map(\.card.cardID), ["GKT-120"])
        XCTAssertEqual(search.search("12 menu").first?.card.cardID, "GKT-12")
        XCTAssertEqual(search.search("espresso").map(\.card.cardID), ["GKT-12"], "body text")
    }

    func testRecentItemsComeFirstAndCommandsFilterByWords() {
        let lanes = [lane("todo"), lane("done")]
        let commands = CommandBarCatalog.commands(boards: [(key: "r|Pets", name: "Pets")], lanes: lanes, hasSelectedCard: true)
        XCTAssertTrue(commands.contains { $0.action == .moveSelectedDone })
        XCTAssertTrue(commands.contains { $0.action == .moveSelected(laneID: "todo") })
        XCTAssertFalse(CommandBarCatalog.commands(boards: [], lanes: lanes, hasSelectedCard: false).contains { $0.action == .moveSelectedDone })
        XCTAssertEqual(CommandBarCatalog.filter(commands, query: "pets go").map(\.action), [.goToBoard(boardKey: "r|Pets")])
        let ordered = CommandBarCatalog.recentFirst(commands, recents: ["cmd:theme", "cmd:reviews", "gone"])
        XCTAssertEqual(ordered.prefix(2).map(\.id), ["cmd:theme", "cmd:reviews"])
        XCTAssertEqual(ordered.count, commands.count)
    }

    func testRecentsKeepTheLastTwelveWithoutRepeats() {
        let suite = UserDefaults(suiteName: "recents-\(UUID().uuidString)")!
        let recents = CommandBarRecents(defaults: suite)
        for index in 0..<15 { recents.record("a\(index)") }
        recents.record("a10")
        XCTAssertEqual(recents.ids.count, 12)
        XCTAssertEqual(recents.ids.first, "a10")
        XCTAssertEqual(Set(recents.ids).count, 12)
    }

    // MARK: Theme

    func testAThemeKeepsOneToThreeValidColoursAndRoundTripsPerBoard() {
        XCTAssertEqual(BoardTheme(colors: ["#abcdef", "nope", "112233", "445566", "778899"]).colors, ["ABCDEF", "112233", "445566"])
        XCTAssertEqual(BoardTheme(colors: []).colors, [BoardTheme.fallback])
        let defaults = UserDefaults(suiteName: "theme-\(UUID().uuidString)")!
        let store = BoardThemeStore(defaults: defaults)
        XCTAssertNil(store.theme(for: "r|Pets"))
        XCTAssertEqual(store.effective(for: "r|Pets", colorName: "green").colors, ["30D158"], "the README colour is the default")
        let mine = BoardTheme(colors: ["FF0000", "00FF00"], sidebar: .light, grain: true)
        store.save(mine, for: "r|Pets")
        XCTAssertEqual(store.theme(for: "r|Pets"), mine)
        XCTAssertNil(store.theme(for: "r|Zed"))
        store.save(nil, for: "r|Pets")
        XCTAssertNil(store.theme(for: "r|Pets"))
    }

    func testThemeTextStaysReadableOnTheTintedWindowAndTheAccent() {
        let colours = BoardTheme.presets.flatMap(\.theme.colors) + BoardTheme.named.values + ["FFFFFF", "000000", "FFFF00"]
        for hex in colours {
            let theme = BoardTheme(colors: [hex])
            for dark in [true, false] {
                let base = dark ? "0B101B" : "F3F5F9", text = dark ? "FFFFFF" : "000000"
                let window = BoardTheme.mix(base, with: hex, BoardTheme.washAmount(dark: dark, increasedContrast: false))
                XCTAssertGreaterThanOrEqual(BoardTheme.contrast(text, window), 4.5, "\(hex) \(dark ? "dark" : "light") window")
                XCTAssertGreaterThanOrEqual(BoardTheme.contrast(theme.accent(on: window, dark: dark), window), 4.5, "\(hex) accent")
            }
        }
        XCTAssertEqual(BoardTheme.washAmount(dark: true, increasedContrast: true), 0)
    }

    // MARK: Agents archive

    func testNoAgentToolDeletesACardAndTheGuideSaysAgentsArchive() {
        let names = AgentTools.all.map(\.name)
        XCTAssertEqual(names.filter { $0.contains("delete") || $0.contains("remove") }, ["delete_doc"], "only a documentation page can be deleted")
        for tool in AgentTools.all where tool.name != "delete_doc" {
            XCTAssertFalse(tool.description.lowercased().contains("delete the card"), tool.name)
        }
        XCTAssertTrue(AgentGuide.text().contains("Agents archive, they never delete"))
    }
}

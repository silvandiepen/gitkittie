import XCTest
import TasksAgentTools
import TasksCLIKit
@testable import GitKanbanKit

final class AgentUpdateTests: XCTestCase {
    func testUpdateFormatRoundTripsAndUsesDistinctAppendPaths() throws {
        let entry = AgentUpdate(timestamp: "2026-11-28T10:30:00Z", agent: "codex", cardID: "GITKITTIE-146", kind: .progress, text: "Format complete")
        XCTAssertEqual(try AgentUpdateFormat.decode(AgentUpdateFormat.encode(entry)), entry)
        let first = AgentUpdateFormat.path(for: entry, uniqueID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let second = AgentUpdateFormat.path(for: entry, uniqueID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasPrefix("updates/2026-11-28/"))
    }

    func testConcurrentAgentAppendsUseSeparateFiles() async throws {
        let updates = ["herma", "codex"].map { handle in
            AgentUpdate(timestamp: "2026-11-28T10:30:00Z", agent: handle, cardID: "GITKITTIE-146", kind: .progress, text: "Working")
        }
        let paths = await withTaskGroup(of: String.self, returning: [String].self) { group in
            for update in updates { group.addTask { AgentUpdateFormat.path(for: update) } }
            var paths: [String] = []
            for await path in group { paths.append(path) }
            return paths
        }
        XCTAssertEqual(Set(paths).count, 2)
        XCTAssertTrue(paths.allSatisfy { $0.hasPrefix("updates/2026-11-28/") })
    }

    func testFeedOrderingAndFilters() {
        let entries = [
            AgentUpdate(timestamp: "2026-11-28T10:00:00Z", agent: "herma", cardID: "A-1", kind: .progress, text: "old"),
            AgentUpdate(timestamp: "2026-11-28T11:00:00Z", agent: "codex", cardID: "A-1", kind: .blocked, text: "new"),
            AgentUpdate(timestamp: "2026-11-28T12:00:00Z", agent: "codex", cardID: "A-2", kind: .question, text: "question")
        ]
        XCTAssertEqual(AgentUpdateFormat.ordered(entries).map(\.text), ["question", "new", "old"])
        XCTAssertEqual(AgentUpdateFormat.filtered(entries, agent: "codex", kind: .blocked).map(\.text), ["new"])
    }

    func testMCPAndCLIExposeUpdatePosting() throws {
        XCTAssertTrue(AgentTools.all.contains { $0.name == "post_update" })
        let (invocation, _) = try Commands.parse(["update-post", "--board", "Tasks", "--agent", "codex", "--kind", "progress", "--card", "A-1", "Reached milestone"], environment: [:])
        guard case .run(let plan) = invocation else { return XCTFail("Expected a CLI invocation") }
        XCTAssertEqual(plan.tool, "post_update")
        XCTAssertEqual(plan.arguments["kind"], .string("progress"))
        XCTAssertEqual(plan.arguments["card"], .string("A-1"))
        XCTAssertEqual(plan.arguments["text"], .string("Reached milestone"))
    }
}

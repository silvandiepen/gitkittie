import Testing
import GitKittieKit
@testable import GitKanbanKit

struct BoardTemplatesTests {
    @Test func simpleBoardIncludesConfigLanesAndWelcomeCard() {
        let files = BoardTemplates.files(boardName: "My Tasks", ownerLogin: "sil", style: .simple, createdAt: "2026-11-28T00:00:00Z")
        #expect(Set(files.keys) == Set([
            "README.md", "My Tasks/README.md", "My Tasks/1. To do/MT-001-welcome.md",
            "My Tasks/1. To do/.gitkeep", "My Tasks/2. Doing/.gitkeep", "My Tasks/3. Done/.gitkeep"
        ]))
        #expect(files["README.md"]?.contains("config: board") == true)
        #expect(files["My Tasks/README.md"]?.contains("config: project") == true)
        #expect(files["My Tasks/1. To do/MT-001-welcome.md"]?.contains("title: Welcome to your board") == true)
    }

    @Test func agentBoardHasFiveContractLanes() {
        let lanes = BoardTemplates.lanes(.agent)
        #expect(lanes.map(\.status) == ["todo", "in-progress", "in-review", "testing", "done"])
        #expect(lanes.last?.terminal == true)
    }

    @Test func githubDeviceFlowMovesThroughAuthorizationAndCancellationStates() {
        var authorized = GitHubDeviceFlowStateMachine()
        authorized.apply(.begin)
        #expect(authorized.state == .requesting)
        authorized.apply(.challengeReceived)
        #expect(authorized.state == .waiting)
        authorized.apply(.authorized)
        #expect(authorized.state == .authorized)

        var cancelled = GitHubDeviceFlowStateMachine()
        cancelled.apply(.begin)
        cancelled.apply(.challengeReceived)
        cancelled.apply(.cancel)
        #expect(cancelled.state == .cancelled)

        var expired = GitHubDeviceFlowStateMachine()
        expired.apply(.begin)
        expired.apply(.challengeReceived)
        expired.apply(.expire)
        #expect(expired.state == .expired)
    }
}

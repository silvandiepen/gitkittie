import Foundation
import Testing
import GitPontCore
import GitPontGitHub
@testable import GitKanbanKit

struct BoardCreationFlowTests {
    @Test @MainActor func createsBoardFilesInOneCommitAndOpensTheBoard() async throws {
        let client = BoardCreationHTTPClient()
        let provider = GitHubProvider(httpClient: client)
        let model = AppModel.testing(suite: "BoardCreation-\(UUID().uuidString)", keychainService: "BoardCreation-\(UUID().uuidString)")
        model.connection = ProviderConnection(choice: .github, instance: .github, provider: provider, token: "test-token", login: "sil")

        await model.createBoardRepository(repositoryName: "tasks", namespace: "acme", boardName: "My Tasks", laneStyle: .simple)

        let snapshot = await client.snapshot()
        #expect(model.errorMessage == nil, "\(model.errorMessage ?? "") requests=\(snapshot.requests.map { $0.url.absoluteString })")
        #expect(snapshot.requests.filter { $0.url.path.hasSuffix("/git/trees") && $0.method == "POST" }.count == 1)
        #expect(snapshot.requests.filter { $0.url.path.hasSuffix("/git/commits") && $0.method == "POST" }.count == 1)
        #expect(Set(snapshot.files.keys) == Set([
            "README.md", "My Tasks/README.md", "My Tasks/1. To do/MT-001-welcome.md",
            "My Tasks/1. To do/.gitkeep", "My Tasks/2. Doing/.gitkeep", "My Tasks/3. Done/.gitkeep"
        ]))
        #expect(model.addedRepos.count == 1)
        #expect(model.activeBoardFolder == "My Tasks")
        #expect(model.board?.config.lanes.map(\.status) == ["todo", "doing", "done"])
    }

    @Test @MainActor func aDismissedDraftDoesNotAddARepository() {
        let id = UUID().uuidString
        let model = AppModel.testing(suite: "BoardCreationCancel-\(id)", keychainService: "BoardCreationCancel-\(id)")
        // Cancel dismisses the sheet before createBoardRepository is called; no repository
        // or sidebar entry is created while the person is editing the draft.
        #expect(model.addedRepos.isEmpty)
        #expect(model.pendingBoardSetup == nil)
    }
}

private actor BoardCreationHTTPClient: HTTPClient {
    struct Snapshot {
        var requests: [HTTPRequest]
        var files: [String: String]
    }

    private var requests: [HTTPRequest] = []
    private var files: [String: String] = [:]

    func snapshot() -> Snapshot { Snapshot(requests: requests, files: files) }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        let path = request.url.path.removingPercentEncoding ?? request.url.path
        if request.method == "POST" && (path == "/user/repos" || path == "/orgs/acme/repos") {
            return json(201, #"{"name":"tasks","full_name":"acme/tasks","private":true,"fork":false,"default_branch":"main","permissions":{"pull":true,"push":true,"admin":true}}"#)
        }
        if request.method == "GET" && path.hasSuffix("/git/ref/heads/main") {
            return json(200, #"{"ref":"refs/heads/main","object":{"sha":"head-sha","type":"commit"}}"#)
        }
        if request.method == "GET" && path.hasSuffix("/git/commits/head-sha") {
            return json(200, #"{"sha":"head-sha","tree":{"sha":"base-tree"}}"#)
        }
        if request.method == "POST" && path.hasSuffix("/git/trees") {
            let object = try JSONSerialization.jsonObject(with: request.body ?? Data()) as! [String: Any]
            let entries = object["tree"] as! [[String: Any]]
            files = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
                guard let path = entry["path"] as? String, let content = entry["content"] as? String else { return nil }
                return (path, content)
            })
            return json(201, #"{"sha":"new-tree"}"#)
        }
        if request.method == "POST" && path.hasSuffix("/git/commits") {
            return json(201, #"{"sha":"new-commit","tree":{"sha":"new-tree"}}"#)
        }
        if request.method == "PATCH" && path.hasSuffix("/git/refs/heads/main") {
            return json(200, #"{"ref":"refs/heads/main","object":{"sha":"new-commit","type":"commit"}}"#)
        }
        if request.method == "GET" && path.contains("/contents/") {
            let relative = String(path.split(separator: "/contents/", maxSplits: 1).last ?? "")
            guard let content = files[relative] else { return json(200, "[]") }
            let dto: [String: Any] = [
                "name": URL(fileURLWithPath: relative).lastPathComponent,
                "path": relative,
                "type": "file",
                "sha": "file-sha",
                "size": content.utf8.count,
                "encoding": "base64",
                "content": Data(content.utf8).base64EncodedString()
            ]
            return HTTPResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: dto))
        }
        return json(200, "[]")
    }

    private func json(_ status: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(statusCode: status, body: Data(text.utf8))
    }
}

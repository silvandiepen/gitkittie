import GitPontCore
import XCTest
@testable import GitKittieKit

final class ReposServiceTests: XCTestCase {
    func testReposServiceIsConstructible() {
        _ = GitHubReposService(userAgent: "GitKittieKitTests")
    }

    func testDecodesUserReposArray() throws {
        let json = """
        [
          {
            "name": "gitfolder",
            "full_name": "sil/gitfolder",
            "private": false,
            "owner": { "login": "sil", "id": 1 },
            "clone_url": "https://github.com/sil/gitfolder.git",
            "default_branch": "main"
          },
          {
            "name": "secret-lab",
            "full_name": "acme/secret-lab",
            "private": true,
            "owner": { "login": "acme", "id": 2 },
            "clone_url": "https://github.com/acme/secret-lab.git",
            "default_branch": "develop"
          }
        ]
        """
        let repos = try JSONDecoder().decode([GitHubRepo].self, from: Data(json.utf8))
        XCTAssertEqual(repos.count, 2)

        let first = repos[0]
        XCTAssertEqual(first.name, "gitfolder")
        XCTAssertEqual(first.fullName, "sil/gitfolder")
        XCTAssertEqual(first.id, "sil/gitfolder")
        XCTAssertEqual(first.ownerLogin, "sil")
        XCTAssertEqual(first.cloneURL, URL(string: "https://github.com/sil/gitfolder.git"))
        XCTAssertEqual(first.defaultBranch, "main")
        XCTAssertFalse(first.isPrivate)

        let second = repos[1]
        XCTAssertEqual(second.ownerLogin, "acme")
        XCTAssertEqual(second.defaultBranch, "develop")
        XCTAssertTrue(second.isPrivate)
    }

    func testListRepositoriesFollowsNextPaginationLink() async throws {
        let service = GitHubReposService(httpClient: TestHTTPClient { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.headers["Authorization"], "Bearer repo-token")

            switch request.url.absoluteString {
            case "https://api.github.com/user/repos?per_page=100&sort=updated":
                return HTTPResponse(
                    statusCode: 200,
                    headers: ["Link": "<https://api.github.com/user/repos?page=2&per_page=100>; rel=\"next\""],
                    body: Self.reposPageJSON(name: "first", fullName: "sil/first")
                )
            case "https://api.github.com/user/repos?page=2&per_page=100":
                return HTTPResponse(statusCode: 200, body: Self.reposPageJSON(name: "second", fullName: "acme/second"))
            default:
                XCTFail("Unexpected request: \(request.url)")
                return HTTPResponse(statusCode: 404)
            }
        })

        let repositories = try await service.listRepositories(token: "repo-token")

        XCTAssertEqual(repositories.map(\.fullName), ["sil/first", "acme/second"])
        XCTAssertEqual(repositories.map(\.ownerLogin), ["sil", "acme"])
        XCTAssertEqual(repositories.map(\.defaultBranch), ["main", "main"])
        XCTAssertEqual(repositories.map(\.cloneURL.absoluteString), [
            "https://github.com/sil/first.git", "https://github.com/acme/second.git"
        ])
    }

    private static func reposPageJSON(name: String, fullName: String) -> Data {
        Data("""
        [
          {
            "name": "\(name)",
            "full_name": "\(fullName)",
            "private": false,
            "fork": false,
            "clone_url": "https://github.com/\(fullName).git",
            "default_branch": "main"
          }
        ]
        """.utf8)
    }
}

import XCTest
import GitKittieKit
import GitPontCore
import GitPontGitHub
@testable import GitKanbanKit

@MainActor
final class ReviewMigrationTests: XCTestCase {
    func testInBoardRequestTakesPrecedenceOverLegacyCopy() async {
        let primary = InMemoryBoardSource(files: [
            "Board/review/new/review.md": "---\nid: same\ntitle: New copy\nitems: []\n---\n"
        ])
        let legacy = InMemoryBoardSource(files: [
            "Board/review/same/review.md": "---\nid: same\ntitle: Old copy\nitems: []\n---\n",
            "Board/review/old/review.md": "---\nid: old\ntitle: Legacy only\nitems: []\n---\n"
        ])

        let requests = await AppModel.loadBoardReviews(source: primary, legacySource: legacy,
                                                       projectFolder: "Board", primaryFolder: "Board/review")

        XCTAssertEqual(requests.map(\.id).sorted(), ["old", "same"])
        XCTAssertEqual(requests.first(where: { $0.id == "same" })?.title, "New copy")
        XCTAssertEqual(requests.first(where: { $0.id == "old" })?.sourceHint, .projectAssets)
    }

    func testLegacySourceIsOptionalDuringMigration() async {
        let primary = InMemoryBoardSource(files: [
            "Board/review/new/review.md": "---\nid: new\ntitle: New\nitems: []\n---\n"
        ])

        let requests = await AppModel.loadBoardReviews(source: primary, legacySource: nil,
                                                       projectFolder: "Board", primaryFolder: "Board/review")

        XCTAssertEqual(requests.map(\.id), ["new"])
        XCTAssertEqual(requests.first?.sourceHint, .primary)
    }

    func testLegacyRequestsUseTheirOwnOutboxAndOnlyTheSharedTasksRepository() throws {
        let model = AppModel()
        let shared = AddedRepo(namespace: "silvandiepen", name: "tasks", branch: "main", isPrivate: true)
        let other = AddedRepo(namespace: "example", name: "tasks", branch: "main", isPrivate: true)
        model.addedRepos = [shared, other]
        model.connection = ProviderConnection(choice: .github, instance: .github,
                                              provider: GitHubProvider(httpClient: UncachedHTTPClient()),
                                              token: "test-token", login: "sil")
        var request = Review.parse("---\nid: legacy\n---\n", folder: "Board/review/legacy")
        request.origin = shared.id
        request.sourceHint = .projectAssets

        let source = try XCTUnwrap(model.reviewSource(for: request) as? OutboxSource)
        XCTAssertEqual(source.repoKey, AppModel.legacyReviewRepoKey)
        XCTAssertTrue(source.webURL(forPath: request.path)?.path.contains("/silvandiepen/project-assets/") == true)

        request.origin = other.id
        XCTAssertNil(model.reviewSource(for: request))
    }
}

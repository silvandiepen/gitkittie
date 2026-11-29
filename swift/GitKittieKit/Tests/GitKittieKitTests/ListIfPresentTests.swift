import XCTest
@testable import GitKittieKit

/// A missing lane folder reads as an empty lane; only a halting error (a rate limit)
/// stops the load, so the app can keep its last copy instead of showing an empty board.
final class ListIfPresentTests: XCTestCase {
    private struct Halting: BoardLoadHaltingError { var haltsBoardLoad: Bool }
    private struct Missing: Error {}

    private struct Failing: BoardFileSource {
        let error: Error
        func list(_ directory: String) async throws -> [BoardFileEntry] { throw error }
        func readText(_ path: String) async throws -> String { throw error }
    }

    func testAMissingFolderIsEmpty() async throws {
        let entries = try await RemoteBoardStore.listIfPresent(Failing(error: Missing()), "Board/2. In Progress")
        XCTAssertTrue(entries.isEmpty)
    }

    func testANonHaltingProviderErrorIsEmpty() async throws {
        let entries = try await RemoteBoardStore.listIfPresent(Failing(error: Halting(haltsBoardLoad: false)), "Board/1. To do")
        XCTAssertTrue(entries.isEmpty)
    }

    func testARateLimitStopsTheLoad() async {
        do {
            _ = try await RemoteBoardStore.listIfPresent(Failing(error: Halting(haltsBoardLoad: true)), "Board/1. To do")
            XCTFail("expected the halting error")
        } catch {
            XCTAssertTrue(error is Halting)
        }
    }
}

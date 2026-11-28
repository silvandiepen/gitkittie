import XCTest
@testable import GitKanbanKit

@MainActor
final class ReviewPushOfferTests: XCTestCase {
    func testAddedRepoOfferCanBeDismissedOnlyOnce() {
        let suite = "ReviewPushOfferTests.\(UUID().uuidString)"
        let model = AppModel(appGroup: suite, keychainService: suite, migratesLegacyStorage: false,
                             storageDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        model.notificationsAllowed = true
        model.instantNotifications["octo/tasks"] = .needsChannel
        model.reviewPushOfferRepoID = "octo/tasks"
        XCTAssertTrue(model.shouldOfferReviewPushForAddedRepo)

        model.dismissReviewPushOffer()
        XCTAssertFalse(model.shouldOfferReviewPushForAddedRepo)
        model.reviewPushOfferRepoID = "octo/tasks"
        XCTAssertFalse(model.shouldOfferReviewPushForAddedRepo)

        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

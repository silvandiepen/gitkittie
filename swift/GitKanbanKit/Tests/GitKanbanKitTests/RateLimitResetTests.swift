import XCTest
@testable import GitKanbanKit

final class RateLimitResetTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "RateLimitResetTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @MainActor func testAResetStillAheadIsKept() {
        let d = defaults()
        let now = Date()
        let ahead = now.addingTimeInterval(600)
        d.set(ahead, forKey: "gitkanban.providerRateLimitReset")
        XCTAssertEqual(AppModel.pendingRateLimitReset(in: d, now: now), ahead)
    }

    @MainActor func testAResetThatHasPassedIsDroppedSoTheBannerDoesNotStick() {
        let d = defaults()
        let now = Date()
        d.set(now.addingTimeInterval(-60), forKey: "gitkanban.providerRateLimitReset")
        XCTAssertNil(AppModel.pendingRateLimitReset(in: d, now: now))
        XCTAssertNil(d.object(forKey: "gitkanban.providerRateLimitReset"))
    }
}

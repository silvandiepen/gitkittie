import XCTest
@testable import GitKanbanKit

final class BackgroundCheckPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func budget(remaining: Int, calls: Int = 0) -> ProviderBudget {
        ProviderBudget(limit: 5_000, remaining: remaining, resetAt: now.addingTimeInterval(1_800), callsThisHour: calls, freeThisHour: 0)
    }
    private func skip(_ budget: ProviderBudget?, last: TimeInterval?, force: Bool = false) -> Bool {
        BackgroundCheckPolicy.shouldSkip(budget: budget, lastCheck: last.map { now.addingTimeInterval(-$0) }, now: now, force: force)
    }

    func testTheFirstRoundAndARoundAfterTheIntervalRun() {
        XCTAssertFalse(skip(nil, last: nil))
        XCTAssertFalse(skip(budget(remaining: 4_000), last: 240))
    }

    func testTwoTimersAskingTogetherAreOneRound() {
        XCTAssertTrue(skip(budget(remaining: 4_000), last: 0.05))
        XCTAssertTrue(skip(nil, last: 30))
    }

    func testAPushIsNotHeldToTheMinimumSpacing() {
        XCTAssertFalse(skip(budget(remaining: 4_000), last: 5, force: true))
    }

    func testALowBudgetMeansOneRoundEveryFifteenMinutes() {
        XCTAssertTrue(skip(budget(remaining: 900), last: 600))
        XCTAssertFalse(skip(budget(remaining: 900), last: 16 * 60))
        XCTAssertTrue(skip(budget(remaining: 900), last: 600, force: true))
    }

    func testAnExhaustedBudgetStopsEverythingBackgroundIncludingAPush() {
        XCTAssertTrue(skip(budget(remaining: 200), last: 3_600))
        XCTAssertTrue(skip(budget(remaining: 200), last: 3_600, force: true))
    }

    func testADeviceThatUsedItsShareOfTheHourSlowsDownWhileTheHostLooksFine() {
        XCTAssertFalse(skip(budget(remaining: 4_000, calls: BackgroundCheckPolicy.deviceHourlyCap - 1), last: 240))
        XCTAssertTrue(skip(budget(remaining: 4_000, calls: BackgroundCheckPolicy.deviceHourlyCap), last: 240))
        XCTAssertFalse(skip(budget(remaining: 4_000, calls: BackgroundCheckPolicy.deviceHourlyCap), last: 16 * 60))
    }
}

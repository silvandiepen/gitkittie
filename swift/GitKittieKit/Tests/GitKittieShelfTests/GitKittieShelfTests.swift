import XCTest
@testable import GitKittieShelf

final class GitKittieShelfTests: XCTestCase {
    func testLoginLinks() {
        let link = ShelfLoginLink("  https://shelf.hakobs.com/login/shelf_link_abc123 \n")
        XCTAssertEqual(link?.origin.absoluteString, "https://shelf.hakobs.com")
        XCTAssertEqual(link?.secret, "shelf_link_abc123")
        XCTAssertNil(ShelfLoginLink("shelf_link_abc123"))
        XCTAssertNil(ShelfLoginLink("https://shelf.hakobs.com/login/other"))
        XCTAssertNil(ShelfLoginLink("ftp://shelf.hakobs.com/login/shelf_link_a"))
        XCTAssertNil(ShelfLoginLink("https://shelf.hakobs.com/x/login/shelf_link_a"))
    }

    func testOnlyAHigherWholeBuildNumberIsAnUpdate() {
        XCTAssertTrue(ShelfUpdates.isNewer("84", than: "83"))
        XCTAssertTrue(ShelfUpdates.isNewer("100", than: "99"))
        XCTAssertFalse(ShelfUpdates.isNewer("83", than: "83"))
        XCTAssertFalse(ShelfUpdates.isNewer("82", than: "83"))
        XCTAssertFalse(ShelfUpdates.isNewer("84a", than: "83"))
        XCTAssertFalse(ShelfUpdates.isNewer("84", than: ""))
    }

    func testNewestBuildForThePlatform() throws {
        let json = """
        {"builds": [
          {"id": "a", "app": "gitkittie-terminal", "channel": "dev", "platform": "ios", "version": "0.1.0", "build": "9",
           "branch": "main", "created_at": 1, "download_url": "https://s/dl/a", "install_url": "itms-services://?x"},
          {"id": "b", "app": "gitkittie-terminal", "channel": "dev", "platform": "ios", "version": "0.1.0", "build": "83",
           "branch": null, "created_at": 2, "download_url": "https://s/dl/b"},
          {"id": "c", "app": "gitkittie-terminal", "channel": "dev", "platform": "macos", "version": "0.1.0", "build": "90",
           "created_at": 3},
          {"id": "d", "app": "gitkittie-terminal", "channel": "dev", "platform": "ios", "version": "0.1.0", "build": "x",
           "created_at": 4}
        ]}
        """
        let builds = try ShelfClient.decoder.decode(ShelfClient.BuildsResponse.self, from: Data(json.utf8)).builds
        XCTAssertEqual(builds.count, 4)
        XCTAssertEqual(builds[0].installUrl?.scheme, "itms-services")
        XCTAssertEqual(ShelfUpdates.newest(builds, for: .ios)?.id, "b")
        XCTAssertEqual(ShelfUpdates.newest(builds, for: .macos)?.id, "c")
    }
}

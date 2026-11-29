import GitPontCore
import XCTest
@testable import GitKittieKit

/// Compile/link-level checks that the shared services expose a usable public API.
/// (Keychain and network calls are not exercised here — they need entitlements /
/// live endpoints; those are covered by the apps' integration tests.)
final class ServicesTests: XCTestCase {
    func testKeychainServiceIsConstructible() {
        _ = KeychainService(service: "app.hakobs.gitkittie.tests", account: "token")
    }

    func testOAuthServiceIsConstructible() {
        _ = GitHubOAuthService(clientID: "test-client-id", userAgent: "GitKittieKitTests")
    }

    func testDeviceAuthorizationValueSemantics() {
        let url = URL(string: "https://github.com/login/device")!
        let a = GitHubDeviceAuthorization(deviceCode: "d", userCode: "u", verificationURI: url, expiresIn: 900, interval: 5)
        let b = a
        XCTAssertEqual(a, b)
    }

    func testOAuthDeviceAuthorizationPostsExpectedRequest() async throws {
        let service = GitHubOAuthService(clientID: "client-123", scope: "repo read:user", httpClient: TestHTTPClient { request in
            XCTAssertEqual(request.url.absoluteString, "https://github.com/login/device/code")
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.headers["Accept"], "application/json")
            XCTAssertEqual(request.headers["Content-Type"], "application/x-www-form-urlencoded")
            let body = try XCTUnwrap(String(data: try XCTUnwrap(request.body), encoding: .utf8))
            let fields = Set(body.split(separator: "&").compactMap { String($0).removingPercentEncoding })
            XCTAssertEqual(fields, ["client_id=client-123", "scope=repo read:user"])
            let data = Data("""
            {
              "device_code": "device-abc",
              "user_code": "ABCD-EFGH",
              "verification_uri": "https://github.com/login/device",
              "expires_in": 900,
              "interval": 5
            }
            """.utf8)
            return HTTPResponse(statusCode: 200, body: data)
        })

        let authorization = try await service.requestDeviceAuthorization()

        XCTAssertEqual(authorization.deviceCode, "device-abc")
        XCTAssertEqual(authorization.userCode, "ABCD-EFGH")
        XCTAssertEqual(authorization.verificationURI, URL(string: "https://github.com/login/device"))
        XCTAssertEqual(authorization.expiresIn, 900)
        XCTAssertEqual(authorization.interval, 5)
    }
}

struct TestHTTPClient: HTTPClient {
    let handle: @Sendable (HTTPRequest) throws -> HTTPResponse

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try handle(request)
    }
}

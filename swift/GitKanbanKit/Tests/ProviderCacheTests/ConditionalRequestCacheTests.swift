import Foundation
import GitPontCore
import XCTest
@testable import GitKanbanKit

private final class FakeHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _seen: [HTTPRequest] = []
    var respond: @Sendable (HTTPRequest) -> HTTPResponse = { _ in HTTPResponse(statusCode: 200) }
    var seen: [HTTPRequest] { lock.lock(); defer { lock.unlock() }; return _seen }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.lock(); _seen.append(request); lock.unlock()
        return respond(request)
    }
}

/// Answers 304 for the validator it last handed out, otherwise 200 with `etag`.
private func etagged(_ etag: String, body: String = "body") -> @Sendable (HTTPRequest) -> HTTPResponse {
    { request in
        if request.headers["If-None-Match"] == etag {
            return HTTPResponse(statusCode: 304, headers: ["X-RateLimit-Remaining": "4999"])
        }
        return HTTPResponse(statusCode: 200, headers: ["ETag": etag, "X-RateLimit-Remaining": "10"], body: Data(body.utf8))
    }
}

final class ConditionalRequestCacheTests: XCTestCase {
    private var directory: URL!
    private let url = URL(string: "https://api.github.com/repos/o/r/contents/a")!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("provider-cache-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func get(_ client: some HTTPClient, _ url: URL? = nil, token: String = "Bearer one", accept: String = "json") async throws -> HTTPResponse {
        var headers = ["Accept": accept]
        if !token.isEmpty { headers["Authorization"] = token }
        return try await client.send(HTTPRequest(method: "GET", url: url ?? self.url, headers: headers))
    }

    func testSecondGetSendsValidatorAndAnswers304FromTheStoredBody() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        let first = try await get(cache)
        XCTAssertEqual(first.statusCode, 200)
        let second = try await get(cache)
        XCTAssertEqual(fake.seen[1].headers["If-None-Match"], "\"v1\"")
        XCTAssertEqual(second.statusCode, 200)
        XCTAssertEqual(String(data: second.body, encoding: .utf8), "body")
        XCTAssertEqual(second.header("ETag"), "\"v1\"")
        XCTAssertEqual(second.header("X-RateLimit-Remaining"), "4999")
    }

    func testNewETagReplacesTheEntry() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"", body: "old")
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        _ = try await get(cache)
        fake.respond = etagged("\"v2\"", body: "new")
        let changed = try await get(cache)
        XCTAssertEqual(String(data: changed.body, encoding: .utf8), "new")
        let again = try await get(cache)
        XCTAssertEqual(fake.seen.last?.headers["If-None-Match"], "\"v2\"")
        XCTAssertEqual(String(data: again.body, encoding: .utf8), "new")
    }

    func testLastModifiedIsUsedWithoutAnETag() async throws {
        let fake = FakeHTTP()
        fake.respond = { request in
            request.headers["If-Modified-Since"] == "Mon" ? HTTPResponse(statusCode: 304)
                : HTTPResponse(statusCode: 200, headers: ["Last-Modified": "Mon"], body: Data("x".utf8))
        }
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        _ = try await get(cache)
        let second = try await get(cache)
        XCTAssertEqual(second.statusCode, 200)
        XCTAssertEqual(second.body, Data("x".utf8))
    }

    func testNonGetPassesThroughUntouched() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        _ = try await get(cache)
        _ = try await cache.send(HTTPRequest(method: "PUT", url: url, headers: ["Authorization": "Bearer one"], body: Data("b".utf8)))
        XCTAssertEqual(fake.seen[1].method, "PUT")
        XCTAssertNil(fake.seen[1].headers["If-None-Match"])
    }

    func testGetWithoutAuthorizationIsNotCached() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        _ = try await get(cache, token: "")
        _ = try await get(cache, token: "")
        XCTAssertNil(fake.seen[1].headers["If-None-Match"])
    }

    func testRequestsWithTheirOwnValidatorPassThrough() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        let response = try await cache.send(HTTPRequest(method: "GET", url: url,
            headers: ["Authorization": "Bearer one", "If-None-Match": "\"v1\""]))
        XCTAssertEqual(response.statusCode, 304)
    }

    func testDifferentAuthorizationsAndAcceptHeadersDoNotShareEntries() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        _ = try await get(cache, token: "Bearer one")
        _ = try await get(cache, token: "Bearer two")
        XCTAssertNil(fake.seen[1].headers["If-None-Match"])
        _ = try await get(cache, token: "Bearer one", accept: "raw")
        XCTAssertNil(fake.seen[2].headers["If-None-Match"])
    }

    func testBodyOverTheLimitIsNotStored() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"", body: String(repeating: "a", count: 200))
        let cache = ConditionalRequestCache(inner: fake, directory: directory, maxBodyBytes: 100)
        _ = try await get(cache)
        _ = try await get(cache)
        XCTAssertNil(fake.seen[1].headers["If-None-Match"])
    }

    func testSurvivesBeingRecreatedFromDisk() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        _ = try await get(ConditionalRequestCache(inner: fake, directory: directory))
        let reopened = ConditionalRequestCache(inner: fake, directory: directory)
        let response = try await get(reopened)
        XCTAssertEqual(fake.seen[1].headers["If-None-Match"], "\"v1\"")
        XCTAssertEqual(String(data: response.body, encoding: .utf8), "body")
    }

    func testTokenIsNeverWrittenToDisk() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        _ = try await get(ConditionalRequestCache(inner: fake, directory: directory), token: "Bearer s3cr3t-token")
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            XCTAssertFalse(file.lastPathComponent.contains("s3cr3t"))
            XCTAssertFalse(try String(decoding: Data(contentsOf: file), as: UTF8.self).contains("s3cr3t"))
        }
    }

    func testEvictionKeepsTheTotalUnderTheCap() async throws {
        let fake = FakeHTTP()
        fake.respond = { _ in HTTPResponse(statusCode: 200, headers: ["ETag": "\"e\""], body: Data(repeating: 97, count: 300)) }
        let cache = ConditionalRequestCache(inner: fake, directory: directory, capacityBytes: 2_000)
        for number in 0..<20 { _ = try await get(cache, URL(string: "https://api.github.com/x/\(number)")!) }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let total = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        XCTAssertLessThanOrEqual(total, 2_000)
        XCTAssertFalse(files.isEmpty)
        // The newest entry is the one kept.
        _ = try await get(cache, URL(string: "https://api.github.com/x/19")!)
        XCTAssertEqual(fake.seen.last?.headers["If-None-Match"], "\"e\"")
    }

    func testCorruptFileIsTreatedAsMissing() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        _ = try await get(ConditionalRequestCache(inner: fake, directory: directory))
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            try Data("not json".utf8).write(to: file)
        }
        let response = try await get(ConditionalRequestCache(inner: fake, directory: directory))
        XCTAssertNil(fake.seen[1].headers["If-None-Match"])
        XCTAssertEqual(response.statusCode, 200)
    }

    func testRemoveAllForgetsEverything() async throws {
        let fake = FakeHTTP(); fake.respond = etagged("\"v1\"")
        let cache = ConditionalRequestCache(inner: fake, directory: directory)
        _ = try await get(cache)
        await cache.removeAll()
        _ = try await get(cache)
        XCTAssertNil(fake.seen[1].headers["If-None-Match"])
    }
}

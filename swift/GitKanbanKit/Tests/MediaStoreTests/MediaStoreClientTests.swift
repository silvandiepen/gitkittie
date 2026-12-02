import GitKittieKit
import XCTest
@testable import GitKanbanKit

final class FakeTransport: MediaTransport, @unchecked Sendable {
    struct Sent { let request: URLRequest; let body: Data? }
    private let lock = NSLock()
    private var _sent: [Sent] = []
    var sent: [Sent] { lock.withLock { _sent } }
    var respond: @Sendable (URLRequest) -> (Int, Data) = { _ in (200, Data()) }

    func send(_ request: URLRequest, body: Data?) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _sent.append(Sent(request: request, body: body)) }
        let (status, data) = respond(request)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

final class MediaStoreClientTests: XCTestCase {
    let config = MediaConfig(url: "https://media.example.workers.dev", space: String(repeating: "a", count: 32),
                             key: String(repeating: "c", count: 64))
    let objectHash = String(repeating: "1", count: 64)

    func testPutBuildsRequest() async throws {
        let transport = FakeTransport()
        try await MediaStoreClient(config: config, transport: transport).put(sha256: objectHash, data: Data([1, 2]), mimeType: "image/png")
        let sent = try XCTUnwrap(transport.sent.first)
        XCTAssertEqual(sent.request.httpMethod, "PUT")
        XCTAssertEqual(sent.request.url?.absoluteString, "https://media.example.workers.dev/v1/spaces/\(config.space)/objects/\(objectHash)")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer \(config.key)")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(sent.body, Data([1, 2]))
    }

    func testGetHeadDeleteUsageList() async throws {
        let transport = FakeTransport()
        let client = MediaStoreClient(config: config, transport: transport)
        transport.respond = { request in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", let p) where p.hasSuffix("/usage"): return (200, Data(#"{"objects":3,"bytes":99}"#.utf8))
            case ("GET", let p) where p.hasSuffix("/objects"):
                return (200, Data(#"{"objects":[{"sha256":"\#(self.objectHash)","size":5,"uploaded":"2026-12-01T00:00:00Z"}],"cursor":"next"}"#.utf8))
            case ("GET", _): return (200, Data("bytes".utf8))
            case ("HEAD", _): return (404, Data())
            default: return (204, Data())
            }
        }
        let fetched = try await client.get(sha256: objectHash)
        XCTAssertEqual(fetched, Data("bytes".utf8))
        let exists = try await client.exists(sha256: objectHash)
        XCTAssertFalse(exists)
        try await client.delete(sha256: objectHash)
        let usage = try await client.usage()
        XCTAssertEqual(usage, MediaUsage(objects: 3, bytes: 99))
        let page = try await client.list(cursor: "abc")
        XCTAssertEqual(page.cursor, "next")
        XCTAssertEqual(page.objects.first?.size, 5)
        XCTAssertEqual(transport.sent.last?.request.url?.query, "cursor=abc")
    }

    func testErrorsMapAndNeverCarryTheKey() async {
        let transport = FakeTransport()
        let client = MediaStoreClient(config: config, transport: transport)
        let cases: [(Int, MediaStoreError)] = [(401, .unauthorized), (403, .unauthorized), (404, .notFound), (413, .tooLarge),
                                               (429, .quotaExceeded), (507, .quotaExceeded), (500, .server(status: 500)), (400, .rejected(status: 400))]
        for (status, expected) in cases {
            transport.respond = { _ in (status, Data("key \(self.config.key)".utf8)) }
            do { _ = try await client.get(sha256: objectHash); XCTFail("should throw") }
            catch let error as MediaStoreError {
                XCTAssertEqual(error, expected)
                XCTAssertFalse("\(error) \(error.localizedDescription)".contains(config.key))
            } catch { XCTFail("\(error)") }
        }
    }

    func testBadHashIsRefusedBeforeSending() async {
        let transport = FakeTransport()
        do { _ = try await MediaStoreClient(config: config, transport: transport).get(sha256: "../x"); XCTFail() } catch {}
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testCreateSpaceSendsClientProof() async throws {
        let transport = FakeTransport()
        let space = String(repeating: "d", count: 32), key = String(repeating: "e", count: 64)
        transport.respond = { _ in (201, Data(#"{"space":"\#(space)","key":"\#(key)"}"#.utf8)) }
        let made = try await MediaStoreClient.createSpace(serviceURL: "https://media.example.workers.dev", clientID: String(repeating: "9", count: 32),
                                                          transport: transport, now: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(made, MediaConfig(url: "https://media.example.workers.dev", space: space, key: key))
        let request = try XCTUnwrap(transport.sent.first?.request)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/spaces")
        let proof = try XCTUnwrap(request.value(forHTTPHeaderField: RelayClientProof.headerName))
        XCTAssertTrue(proof.hasPrefix("id=\(String(repeating: "9", count: 32)),t=1700000000,v1="))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testCreateSpaceRefusedAnswer() async {
        let transport = FakeTransport()
        transport.respond = { _ in (201, Data(#"{"space":"x","key":"y"}"#.utf8)) }
        do {
            _ = try await MediaStoreClient.createSpace(serviceURL: "https://m.example", clientID: "id", transport: transport)
            XCTFail()
        } catch { XCTAssertEqual(error as? MediaStoreError, .invalidResponse) }
    }
}

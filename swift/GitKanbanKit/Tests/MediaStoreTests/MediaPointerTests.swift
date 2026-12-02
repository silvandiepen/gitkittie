import XCTest
@testable import GitKanbanKit

final class MediaPointerTests: XCTestCase {
    private struct Vectors: Decodable {
        struct Vector: Decodable {
            struct Pointer: Decodable { let sha256: String; let size: Int; let type: String; let name: String? }
            let name: String
            let hex: String
            let pointer: Pointer?
        }
        let vectors: [Vector]
    }

    private func bytes(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    /// The shared fixture, also used by the TypeScript side (`packages/gitkanban-core`).
    func testSharedVectors() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packages/gitkanban-core/tests/fixtures/media-pointer-vectors.json")
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)).vectors
        XCTAssertGreaterThan(vectors.count, 40)
        for vector in vectors {
            let data = bytes(vector.hex)
            let parsed = MediaPointer.parse(data)
            if let expected = vector.pointer {
                XCTAssertEqual(parsed, MediaPointer(sha256: expected.sha256, size: expected.size, type: expected.type, name: expected.name), vector.name)
                XCTAssertEqual(parsed?.serialised(), data, "\(vector.name) re-serialises identically")
            } else {
                XCTAssertNil(parsed, vector.name)
            }
        }
    }

    func testLongNameIsDroppedRatherThanBreakingTheLimit() {
        let pointer = MediaPointer(sha256: String(repeating: "a", count: 64), size: 5, type: "image/png",
                                   name: String(repeating: "n", count: 600))
        let data = pointer.serialised()
        XCTAssertLessThanOrEqual(data.count, 512)
        XCTAssertEqual(MediaPointer.parse(data)?.name, nil)
    }

    func testNameWithControlCharacterIsDropped() {
        let pointer = MediaPointer(sha256: String(repeating: "b", count: 64), size: 5, type: "image/png", name: "a\tb")
        XCTAssertNil(MediaPointer.parse(pointer.serialised())?.name)
        XCTAssertNotNil(MediaPointer.parse(pointer.serialised()))
    }

    func testSmallRealFilesAreNotPointers() {
        for text in ["", "# Notes\n", "gitkittie-media\n", "{\"a\":1}\n", "plain text without newline"] {
            XCTAssertNil(MediaPointer.parse(Data(text.utf8)), text)
        }
    }

    func testConfigRoundTrip() throws {
        let config = MediaConfig(url: "https://media.example.workers.dev", space: String(repeating: "0", count: 32),
                                 key: String(repeating: "f", count: 64))
        XCTAssertEqual(try MediaConfig.parse(config.serialised()), config)
        XCTAssertTrue(String(decoding: config.serialised(), as: UTF8.self).hasPrefix("{\n  \"version\": 1,"))
    }

    func testConfigRefusesBadValues() {
        let space = String(repeating: "0", count: 32), key = String(repeating: "f", count: 64)
        let cases = [
            #"{"version":2,"url":"https://a.b","space":"\#(space)","key":"\#(key)"}"#,
            #"{"version":1,"url":"ftp://a.b","space":"\#(space)","key":"\#(key)"}"#,
            #"{"version":1,"url":"http://example.com","space":"\#(space)","key":"\#(key)"}"#,
            #"{"version":1,"url":"https://a.b","space":"\#(space.uppercased().replacingOccurrences(of: "0", with: "A"))","key":"\#(key)"}"#,
            #"{"version":1,"url":"https://a.b","space":"abc","key":"\#(key)"}"#,
            #"{"version":1,"url":"https://a.b","space":"\#(space)","key":"short"}"#,
            "not json", "[]", #"{"url":"https://a.b"}"#
        ]
        for text in cases { XCTAssertThrowsError(try MediaConfig.parse(Data(text.utf8)), text) }
    }
}

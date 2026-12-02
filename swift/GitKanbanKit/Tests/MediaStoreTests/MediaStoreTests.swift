import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import GitKanbanKit

final class FakeObjectClient: MediaObjectClient, @unchecked Sendable {
    private let lock = NSLock()
    private var objects: [String: Data] = [:]
    private(set) var puts = 0, gets = 0, heads = 0
    var failPut = false
    var corrupt = false

    func seed(_ data: Data) -> String {
        let hash = MediaStore.sha256(data)
        lock.withLock { objects[hash] = data }
        return hash
    }
    func has(_ hash: String) -> Bool { lock.withLock { objects[hash] != nil } }

    func put(sha256: String, data: Data, mimeType: String) async throws {
        lock.withLock { puts += 1 }
        if failPut { throw MediaStoreError.server(status: 503) }
        lock.withLock { objects[sha256] = data }
    }
    func get(sha256: String) async throws -> Data {
        lock.withLock { gets += 1 }
        guard let data = lock.withLock({ objects[sha256] }) else { throw MediaStoreError.notFound }
        return corrupt ? data + Data([0]) : data
    }
    func exists(sha256: String) async throws -> Bool { lock.withLock { heads += 1; return objects[sha256] != nil } }
    func delete(sha256: String) async throws { lock.withLock { _ = objects.removeValue(forKey: sha256) } }
    func usage() async throws -> MediaUsage { MediaUsage(objects: objects.count, bytes: objects.values.reduce(0) { $0 + $1.count }) }
    func list(cursor: String?) async throws -> MediaListPage { MediaListPage(objects: [], cursor: nil) }
}

final class MediaStoreTests: XCTestCase {
    private var cache: URL!
    private let configData = MediaConfig(url: "https://media.example.workers.dev", space: String(repeating: "a", count: 32),
                                         key: String(repeating: "b", count: 64)).serialised()

    override func setUp() { cache = FileManager.default.temporaryDirectory.appendingPathComponent("media-test-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: cache) }

    private func store(config: Data?, fake: FakeObjectClient) -> MediaStore {
        MediaStore(loadConfig: { config }, cacheDirectory: cache, clientFactory: { _ in fake })
    }

    private func noisyPNG() -> Data {
        let width = 1500, height = 1000
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var seed: UInt32 = 7
        for i in stride(from: 0, to: bytes.count, by: 4) {
            seed = seed &* 1664525 &+ 1013904223
            bytes[i] = UInt8(truncatingIfNeeded: seed >> 24); bytes[i + 1] = UInt8(truncatingIfNeeded: seed >> 16); bytes[i + 2] = UInt8(truncatingIfNeeded: seed >> 8)
        }
        let context = bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        }
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    func testWithoutMediaJsonPicturesAreCompressedAndStayInTheRepo() async throws {
        let fake = FakeObjectClient()
        let png = noisyPNG()
        let result = try await store(config: nil, fake: fake).store(png, name: "shot.png")
        XCTAssertLessThan(result.data.count, png.count)
        XCTAssertEqual(result.name, "shot.jpg")
        XCTAssertNil(MediaPointer.parse(result.data))
        XCTAssertEqual(fake.puts, 0)
        let kept = try await store(config: nil, fake: fake).store(png, name: "shot.png", keepOriginal: true)
        XCTAssertEqual(kept.data, png)
    }

    func testWithMediaJsonUploadsThenReturnsPointer() async throws {
        let fake = FakeObjectClient()
        let png = noisyPNG()
        let subject = store(config: configData, fake: fake)
        let result = try await subject.store(png, name: "shot.png")
        let pointer = try XCTUnwrap(MediaPointer.parse(result.data))
        let encoded = MediaEncoder.encode(png, name: "shot.png")
        XCTAssertLessThan(encoded.data.count, png.count)
        XCTAssertEqual(pointer.sha256, MediaStore.sha256(encoded.data), "the compressed bytes are what is stored")
        XCTAssertEqual(pointer.size, encoded.data.count)
        XCTAssertEqual(pointer.type, "image/jpeg")
        XCTAssertEqual(pointer.name, "shot.jpg")
        XCTAssertEqual(result.name, "shot.jpg")
        XCTAssertTrue(fake.has(pointer.sha256))
        XCTAssertFalse(fake.has(MediaStore.sha256(png)))
        XCTAssertEqual(fake.puts, 1)
        _ = try await subject.store(png, name: "again.png")
        XCTAssertEqual(fake.puts, 1, "an object the service already has is not uploaded again")
        let usesStore = await subject.usesStore
        XCTAssertTrue(usesStore)
    }

    func testKeepOriginalUploadsTheOriginalBytes() async throws {
        let fake = FakeObjectClient()
        let png = noisyPNG()
        let result = try await store(config: configData, fake: fake).store(png, name: "shot.png", keepOriginal: true)
        let pointer = try XCTUnwrap(MediaPointer.parse(result.data))
        XCTAssertEqual(pointer.sha256, MediaStore.sha256(png))
        XCTAssertEqual(pointer.type, "image/png")
        XCTAssertEqual(result.name, "shot.png")
    }

    func testFailedUploadThrowsAndWritesNoPointer() async {
        let fake = FakeObjectClient()
        fake.failPut = true
        do {
            _ = try await store(config: configData, fake: fake).store(noisyPNG(), name: "a.png")
            XCTFail("should throw")
        } catch { XCTAssertEqual(error as? MediaStoreError, .server(status: 503)) }
    }

    func testSmallNonPicturesAndPointersPassThrough() async throws {
        let fake = FakeObjectClient()
        let subject = store(config: configData, fake: fake)
        let note = Data("a short note".utf8)
        let kept = try await subject.store(note, name: "note.txt")
        XCTAssertEqual(kept.data, note)
        let pointer = MediaPointer(sha256: String(repeating: "a", count: 64), size: 9, type: "image/png", name: "x.png").serialised()
        let same = try await subject.store(pointer, name: "x.png")
        XCTAssertEqual(same.data, pointer)
        XCTAssertEqual(fake.puts, 0)
        let big = Data(repeating: 65, count: MediaStore.inRepoLimit)
        let result = try await subject.store(big, name: "big.bin")
        XCTAssertEqual(MediaPointer.parse(result.data)?.type, "application/octet-stream")
        XCTAssertEqual(fake.puts, 1)
    }

    func testResolveFetchesOnceThenUsesDiskCache() async throws {
        let fake = FakeObjectClient()
        let bytes = Data(repeating: 7, count: 100_000)
        let hash = fake.seed(bytes)
        let pointer = MediaPointer(sha256: hash, size: bytes.count, type: "application/octet-stream").serialised()
        let subject = store(config: configData, fake: fake)
        let first = try await subject.resolve(pointer)
        XCTAssertEqual(first, bytes)
        let second = try await subject.resolve(pointer)
        XCTAssertEqual(second, bytes)
        XCTAssertEqual(fake.gets, 1)
        let fresh = try await store(config: configData, fake: fake).resolve(pointer)
        XCTAssertEqual(fresh, bytes)
        XCTAssertEqual(fake.gets, 1, "a new MediaStore reads the same disk cache")
    }

    func testConcurrentResolvesShareOneFetch() async throws {
        let fake = FakeObjectClient()
        let bytes = Data(repeating: 9, count: 5000)
        let pointer = MediaPointer(sha256: fake.seed(bytes), size: bytes.count, type: "a/b").serialised()
        let subject = store(config: configData, fake: fake)
        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<5 { group.addTask { try await subject.resolve(pointer) } }
            for try await result in group { XCTAssertEqual(result, bytes) }
        }
        XCTAssertEqual(fake.gets, 1)
    }

    func testHashMismatchIsAnErrorAndNothingIsCached() async throws {
        let fake = FakeObjectClient()
        let bytes = Data(repeating: 3, count: 400)
        let pointer = MediaPointer(sha256: fake.seed(bytes), size: bytes.count, type: "a/b").serialised()
        fake.corrupt = true
        let subject = store(config: configData, fake: fake)
        do { _ = try await subject.resolve(pointer); XCTFail() }
        catch { XCTAssertEqual(error as? MediaStoreError, .hashMismatch) }
        fake.corrupt = false
        let ok = try await subject.resolve(pointer)
        XCTAssertEqual(ok, bytes)
    }

    func testDamagedCacheFileIsFetchedAgain() async throws {
        let fake = FakeObjectClient()
        let bytes = Data(repeating: 4, count: 400)
        let hash = fake.seed(bytes)
        let pointer = MediaPointer(sha256: hash, size: bytes.count, type: "a/b").serialised()
        let subject = store(config: configData, fake: fake)
        _ = try await subject.resolve(pointer)
        try Data("garbage".utf8).write(to: cache.appendingPathComponent(hash))
        let again = try await subject.resolve(pointer)
        XCTAssertEqual(again, bytes)
        XCTAssertEqual(fake.gets, 2)
    }

    func testResolveLeavesOrdinaryContentAlone() async throws {
        let subject = store(config: nil, fake: FakeObjectClient())
        for data in [Data(), Data("hello".utf8), Data("gitkittie-media 1\n".utf8)] {
            let resolved = try await subject.resolve(data)
            XCTAssertEqual(resolved, data)
        }
    }

    func testPointerWithoutMediaJsonCannotBeResolved() async {
        let pointer = MediaPointer(sha256: String(repeating: "a", count: 64), size: 1, type: "a/b").serialised()
        do { _ = try await store(config: nil, fake: FakeObjectClient()).resolve(pointer); XCTFail() }
        catch { XCTAssertEqual(error as? MediaStoreError, .notConfigured) }
    }

    func testInvalidMediaJsonThrowsInsteadOfFallingBackToGit() async {
        let subject = store(config: Data("{\"version\":1}".utf8), fake: FakeObjectClient())
        do { _ = try await subject.store(noisyPNG(), name: "a.png"); XCTFail() }
        catch { guard case .invalidConfig = error as? MediaStoreError else { return XCTFail("\(error)") } }
        let uses = await subject.usesStore
        XCTAssertFalse(uses)
    }

    func testDefaultServiceURL() {
        XCTAssertEqual(MediaStore.defaultServiceURL, "https://gitkittie-media.vandipyan.workers.dev")
    }
}

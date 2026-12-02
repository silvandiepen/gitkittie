import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import GitKanbanKit
import GitKittieKit

/// An in-memory media service that can start refusing uploads after a number of puts.
private final class MigrationFakeClient: MediaObjectClient, @unchecked Sendable {
    private let lock = NSLock()
    private var objects: [String: Data] = [:]
    private var puts = 0
    var failAfter: Int?

    var stored: [String: Data] { lock.withLock { objects } }
    var putCount: Int { lock.withLock { puts } }

    func put(sha256: String, data: Data, mimeType: String) async throws {
        try lock.withLock {
            if let failAfter, puts >= failAfter { throw MediaStoreError.server(status: 503) }
            puts += 1
            objects[sha256] = data
        }
    }
    func get(sha256: String) async throws -> Data {
        guard let data = lock.withLock({ objects[sha256] }) else { throw MediaStoreError.notFound }
        return data
    }
    func exists(sha256: String) async throws -> Bool { lock.withLock { objects[sha256] != nil } }
    func delete(sha256: String) async throws {}
    func usage() async throws -> MediaUsage { MediaUsage(objects: 0, bytes: 0) }
    func list(cursor: String?) async throws -> MediaListPage { MediaListPage(objects: [], cursor: nil) }
}

/// The real folder board, with its commits counted.
private final class CountingBoard: MediaMigration.Board, @unchecked Sendable {
    let inner: MediaMigration.FolderBoard
    private let lock = NSLock()
    private var sizes: [Int] = []
    var commits: [Int] { lock.withLock { sizes } }
    init(root: URL) { inner = MediaMigration.FolderBoard(source: LocalFolderSource(root: root, securityScoped: false)) }
    func list(_ directory: String) async throws -> [BoardFileEntry] { try await inner.list(directory) }
    func readData(_ path: String) async throws -> Data { try await inner.readData(path) }
    func commit(_ files: [String: Data], message: String) async throws {
        lock.withLock { sizes.append(files.count) }
        try await inner.commit(files, message: message)
    }
}

final class MediaMigrationTests: XCTestCase {
    private var root: URL!
    private var cache: URL!
    private let config = MediaConfig(url: "https://media.example.workers.dev", space: String(repeating: "a", count: 32),
                                     key: String(repeating: "b", count: 64))

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-\(UUID().uuidString)", isDirectory: true)
        cache = FileManager.default.temporaryDirectory.appendingPathComponent("migration-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: cache)
    }

    // MARK: Helpers

    private func put(_ path: String, _ data: Data) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func read(_ path: String) throws -> Data { try Data(contentsOf: root.appendingPathComponent(path)) }

    private func enableStore() throws { try put(MediaConfig.path, config.serialised()) }

    /// Bytes that are not a picture, unique per seed, `count` long.
    private func blob(_ seed: Int, _ count: Int = 70_000) -> Data {
        var state = UInt32(truncatingIfNeeded: seed) &* 2654435761 &+ 1
        return Data((0..<count).map { _ in state = state &* 1664525 &+ 1013904223; return UInt8(truncatingIfNeeded: state >> 24) })
    }

    private func png(_ seed: Int, side: Int = 400) -> Data {
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        var state = UInt32(truncatingIfNeeded: seed) &+ 99
        for i in stride(from: 0, to: bytes.count, by: 4) {
            state = state &* 1664525 &+ 1013904223
            let v = UInt8(truncatingIfNeeded: state >> 24)
            bytes[i] = v & 0x3F; bytes[i + 1] = (v >> 2) & 0x3F; bytes[i + 2] = (v >> 1) & 0x3F
        }
        let context = bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        }
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private func store(_ client: MigrationFakeClient) -> MediaStore {
        let configURL = root.appendingPathComponent(MediaConfig.path)
        return MediaStore(
            loadConfig: { FileManager.default.fileExists(atPath: configURL.path) ? try Data(contentsOf: configURL) : nil },
            cacheDirectory: cache, clientFactory: { _ in client })
    }

    private func migrate(_ client: MigrationFakeClient, _ board: CountingBoard, _ options: MediaMigration.Options = .init()) async throws -> MediaMigration.Report {
        try await MediaMigration.run(board: board, store: store(client), options: options)
    }

    private func pointer(_ path: String) throws -> MediaPointer? { MediaPointer.parse(try read(path)) }

    // MARK: Tests

    func testDryRunCountsAndChangesNothing() async throws {
        let big = png(1), bigger = png(2, side: 600)
        try put("review/PROJ-1-x/shot.png", big)
        try put("review/PROJ-1-x/shot2.png", bigger)
        try put("attachments/doc.bin", blob(3))
        try put("attachments/tiny.txt", Data("hello".utf8))
        let existing = MediaPointer(sha256: String(repeating: "c", count: 64), size: 9, type: "image/png", name: "a.png").serialised()
        try put("attachments/old.png", existing)
        // No media.json: a dry run does not need one.
        let client = MigrationFakeClient()
        let board = CountingBoard(root: root)
        let before = try ["review/PROJ-1-x/shot.png", "review/PROJ-1-x/shot2.png", "attachments/doc.bin", "attachments/tiny.txt", "attachments/old.png"].map(read)

        let report = try await migrate(client, board, .init(dryRun: true))

        XCTAssertTrue(report.dryRun)
        XCTAssertEqual(report.candidates["review"]?.files, 2)
        XCTAssertEqual(report.candidates["review"]?.bytes, big.count + bigger.count)
        XCTAssertEqual(report.candidates["attachments"]?.files, 1)
        XCTAssertEqual(report.candidates["attachments"]?.bytes, 70_000)
        XCTAssertEqual(report.alreadyPointers, 1)
        XCTAssertEqual(report.small, 1)
        XCTAssertGreaterThan(report.candidates["review"]?.savedBytes ?? 0, 0, "noisy PNGs compress")
        XCTAssertEqual(report.candidates["attachments"]?.savedBytes, 0, "a non-picture is not compressed")
        let expected = [big, bigger].reduce(0) { $0 + $1.count - MediaEncoder.encode($1, name: "x.png").data.count }
        XCTAssertEqual(report.candidates["review"]?.savedBytes, expected)
        let after = try ["review/PROJ-1-x/shot.png", "review/PROJ-1-x/shot2.png", "attachments/doc.bin", "attachments/tiny.txt", "attachments/old.png"].map(read)
        XCTAssertEqual(before, after)
        XCTAssertEqual(client.putCount, 0)
        XCTAssertTrue(board.commits.isEmpty)
        // And no media.json was written.
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(MediaConfig.path).path))
    }

    func testRealRunWithoutMediaJsonIsRefused() async throws {
        try put("review/a.bin", blob(1))
        do {
            _ = try await migrate(MigrationFakeClient(), CountingBoard(root: root))
            XCTFail("should refuse")
        } catch let error as MediaMigrationError {
            XCTAssertEqual(error, .storeOff)
            XCTAssertTrue(error.localizedDescription.contains("Picture Storage"))
        }
        XCTAssertEqual(try read("review/a.bin"), blob(1))
    }

    func testRealRunReplacesLargeFilesWithMatchingPointersAtTheSamePath() async throws {
        try enableStore()
        let picture = png(5)
        let attachment = blob(6)
        let small = Data("tiny".utf8)
        let existing = MediaPointer(sha256: String(repeating: "d", count: 64), size: 5, type: "image/png", name: "o.png").serialised()
        try put("review/R-1/shot.png", picture)
        try put("attachments/doc.bin", attachment)
        try put("attachments/note.txt", small)
        try put("attachments/old.png", existing)
        let client = MigrationFakeClient()
        let board = CountingBoard(root: root)

        let report = try await migrate(client, board)

        XCTAssertEqual(report.migrated, 2)
        XCTAssertNil(report.failure)
        for path in ["review/R-1/shot.png", "attachments/doc.bin"] {
            let p = try XCTUnwrap(pointer(path), path)
            let object = try XCTUnwrap(client.stored[p.sha256], "object for \(path)")
            XCTAssertEqual(object.count, p.size)
            XCTAssertEqual(MediaStore.sha256(object), p.sha256)
        }
        // The pointer sits at the original path, with the real type; the path never changed.
        let shot = try XCTUnwrap(pointer("review/R-1/shot.png"))
        // The name line follows what was stored (shot.jpg when compression made it a JPEG); the path stays.
        XCTAssertTrue(["shot.png", "shot.jpg"].contains(shot.name ?? ""))
        XCTAssertEqual(shot.type, MediaEncoder.pictureType(of: try XCTUnwrap(client.stored[shot.sha256])) == "public.jpeg" ? "image/jpeg" : "image/png")
        XCTAssertTrue(shot.type.hasPrefix("image/"))
        XCTAssertEqual(try XCTUnwrap(client.stored[try XCTUnwrap(pointer("attachments/doc.bin")).sha256]), attachment)
        XCTAssertEqual(try read("attachments/note.txt"), small)
        XCTAssertEqual(try read("attachments/old.png"), existing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("review/R-1/shot.jpg").path))
        XCTAssertEqual(board.commits, [2])
    }

    func testBatchesAreAtMostFiftyAndASecondRunChangesNothing() async throws {
        try enableStore()
        for i in 0..<120 { try put("attachments/f\(String(format: "%03d", i)).bin", blob(i)) }
        let client = MigrationFakeClient()
        let board = CountingBoard(root: root)

        let report = try await migrate(client, board)

        XCTAssertEqual(report.migrated, 120)
        XCTAssertEqual(board.commits, [50, 50, 20])
        XCTAssertEqual(report.commits, 3)
        XCTAssertEqual(client.putCount, 120)
        let snapshot = try (0..<120).map { try read("attachments/f\(String(format: "%03d", $0)).bin") }
        XCTAssertTrue(snapshot.allSatisfy { MediaPointer.parse($0) != nil })

        let again = try await migrate(client, board)
        XCTAssertEqual(again.migrated, 0)
        XCTAssertEqual(again.alreadyPointers, 120)
        XCTAssertEqual(board.commits, [50, 50, 20], "no new commit")
        XCTAssertEqual(client.putCount, 120)
        XCTAssertEqual(try (0..<120).map { try read("attachments/f\(String(format: "%03d", $0)).bin") }, snapshot)
    }

    func testUploadFailureKeepsEarlierBatchesAndLeavesTheRestUntouched() async throws {
        try enableStore()
        for i in 0..<120 { try put("attachments/f\(String(format: "%03d", i)).bin", blob(i)) }
        let client = MigrationFakeClient()
        client.failAfter = 75 // the 76th upload fails: one full batch committed, 25 in the next
        let board = CountingBoard(root: root)

        let report = try await migrate(client, board)

        XCTAssertEqual(report.migrated, 75)
        XCTAssertEqual(board.commits, [50, 25])
        XCTAssertNotNil(report.failure)
        XCTAssertEqual(report.remaining, 45)
        var pointers = 0, untouched = 0
        for i in 0..<120 {
            let path = "attachments/f\(String(format: "%03d", i)).bin"
            let data = try read(path)
            if let p = MediaPointer.parse(data) {
                pointers += 1
                XCTAssertNotNil(client.stored[p.sha256], "no pointer without an object: \(path)")
            } else {
                untouched += 1
                XCTAssertEqual(data, blob(i), "\(path) untouched")
            }
        }
        XCTAssertEqual(pointers, 75)
        XCTAssertEqual(untouched, 45)

        // The service is back: a re-run continues where it stopped.
        client.failAfter = nil
        let rerun = try await migrate(client, board)
        XCTAssertEqual(rerun.migrated, 45)
        XCTAssertEqual(rerun.alreadyPointers, 75)
        XCTAssertNil(rerun.failure)
        XCTAssertEqual(board.commits, [50, 25, 45])
    }

    func testLimitCapsTheFilesProcessed() async throws {
        try enableStore()
        for i in 0..<10 { try put("review/f\(i).bin", blob(i)) }
        let client = MigrationFakeClient()
        let board = CountingBoard(root: root)

        let report = try await migrate(client, board, .init(limit: 4))
        XCTAssertEqual(report.migrated, 4)
        XCTAssertEqual(report.remaining, 6)
        XCTAssertEqual(client.putCount, 4)

        let rest = try await migrate(client, board)
        XCTAssertEqual(rest.migrated, 6)
        XCTAssertEqual(rest.alreadyPointers, 4)
    }

    func testKeepOriginalUploadsTheBytesUnchanged() async throws {
        try enableStore()
        let picture = png(9)
        try put("review/shot.png", picture)
        let client = MigrationFakeClient()

        let report = try await migrate(client, CountingBoard(root: root), .init(keepOriginal: true))

        XCTAssertEqual(report.migrated, 1)
        let p = try XCTUnwrap(pointer("review/shot.png"))
        XCTAssertEqual(client.stored[p.sha256], picture, "byte for byte")
        XCTAssertEqual(p.size, picture.count)
        XCTAssertEqual(report.originalBytes, picture.count)
    }

    func testRunsOnAFolderThroughThePublicEntryPoint() async throws {
        try enableStore()
        try put("attachments/doc.bin", blob(1))
        let client = MigrationFakeClient()
        let report = try await MediaMigration.run(folder: root, options: .init(), clientFactory: { _ in client }, cacheDirectory: cache)
        XCTAssertEqual(report.migrated, 1)
        XCTAssertNotNil(try pointer("attachments/doc.bin"))
    }
}

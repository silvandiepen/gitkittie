import XCTest

@MainActor
final class ReviewAudioPlayerTests: XCTestCase {
    /// A short silent 8 kHz mono WAV on disk.
    private func wav(seconds: Double) throws -> URL {
        let rate = 8000, count = Int(Double(rate) * seconds)
        var data = Data()
        func put32(_ v: Int) { var x = UInt32(v).littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func put16(_ v: Int) { var x = UInt16(v).littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!); put32(36 + count * 2)
        data.append("WAVEfmt ".data(using: .ascii)!); put32(16); put16(1); put16(1); put32(rate); put32(rate * 2); put16(2); put16(16)
        data.append("data".data(using: .ascii)!); put32(count * 2)
        data.append(Data(count: count * 2))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review-audio-\(UUID().uuidString).wav")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testStartingOneSoundStopsTheOther() throws {
        let player = ReviewAudioPlayer()
        let url = try wav(seconds: 3)
        player.start(key: "a", url: url)
        XCTAssertTrue(player.isPlaying("a"))
        player.start(key: "b", url: url)
        XCTAssertTrue(player.isPlaying("b"))
        XCTAssertFalse(player.isActive("a"))
        XCTAssertFalse(player.isPlaying("a"))
        player.stop()
        XCTAssertNil(player.activeKey)
        XCTAssertFalse(player.isPlaying)
    }

    func testToggleStartsPausesAndResumes() async throws {
        let player = ReviewAudioPlayer()
        let url = try wav(seconds: 3)
        await player.toggle(key: "a", url: url, fallback: { nil })
        XCTAssertTrue(player.isPlaying("a"))
        await player.toggle(key: "a", url: url, fallback: { nil })
        XCTAssertTrue(player.isActive("a"))
        XCTAssertFalse(player.isPlaying("a"))
        await player.toggle(key: "a", url: url, fallback: { nil })
        XCTAssertTrue(player.isPlaying("a"))
        await player.toggle(key: "b", url: nil, fallback: { url })
        XCTAssertTrue(player.isPlaying("b"))
        XCTAssertFalse(player.isActive("a"))
        player.stop()
    }

    func testUnresolvableFileLeavesNothingActive() async {
        let player = ReviewAudioPlayer()
        await player.toggle(key: "a", url: nil, fallback: { nil })
        XCTAssertNil(player.activeKey)
    }

    func testDurationLoadsWithoutPlaying() async throws {
        let player = ReviewAudioPlayer()
        await player.loadDuration(key: "a", url: try wav(seconds: 2), fallback: { nil })
        XCTAssertEqual(try XCTUnwrap(player.durations["a"]), 2, accuracy: 0.1)
        XCTAssertNil(player.activeKey)
        XCTAssertEqual(ReviewAudioPlayer.time(65), "1:05")
    }
}

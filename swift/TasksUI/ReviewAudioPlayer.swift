import GitKanbanKit
import GitKittieKit
import AVFoundation
import SwiftUI

/// The one player every audio item of a review shares: the play button on a thumbnail, a card or
/// a row, and the large player of an opened item. Starting one sound stops any other, so a
/// request of ten voice takes never plays over itself. The review screen owns one and hands it
/// down through the environment; leaving the request stops it.
@MainActor @Observable
final class ReviewAudioPlayer {
    /// The item that owns the player now (playing or paused); `nil` when nothing is loaded.
    private(set) var activeKey: String?
    private(set) var isPlaying = false
    /// Seconds into the active item.
    private(set) var progress: Double = 0
    /// Lengths of items whose file has been read, by key.
    private(set) var durations: [String: Double] = [:]

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var loading: Set<String> = []
    /// Called just before sound starts (the iOS audio session, so it plays with the ring switch on silent).
    @ObservationIgnored var prepare: () -> Void = {}

    init() {}

    func isActive(_ key: String) -> Bool { activeKey == key }
    func isPlaying(_ key: String) -> Bool { activeKey == key && isPlaying }

    /// How far the item has played, 0...1; 0 when it is not the active one or its length is unknown.
    func fraction(_ key: String) -> Double {
        guard activeKey == key, let length = durations[key], length > 0 else { return 0 }
        return min(max(progress / length, 0), 1)
    }

    /// Play the item, or pause it when it is the one playing, or resume it when paused. Anything
    /// else that plays stops first. `url` is the stream; `fallback` finds a local copy.
    func toggle(key: String, url: URL?, fallback: @escaping () async -> URL?) async {
        if activeKey == key, player != nil {
            if isPlaying {
                pause()
            } else {
                if let length = durations[key], length > 0, progress >= length - 0.05 { await player?.seek(to: .zero) }
                resume()
            }
            return
        }
        stop()
        activeKey = key
        let resolved: URL?
        if let url { resolved = url } else { resolved = await fallback() }
        // Another item was started while this one resolved: it wins.
        guard activeKey == key else { return }
        guard let resolved else { activeKey = nil; return }
        start(key: key, url: resolved)
    }

    /// Load the item's length, once, without playing it.
    func loadDuration(key: String, url: URL?, fallback: @escaping () async -> URL?) async {
        guard durations[key] == nil, !loading.contains(key) else { return }
        loading.insert(key)
        defer { loading.remove(key) }
        let resolved: URL?
        if let url { resolved = url } else { resolved = await fallback() }
        guard let resolved else { return }
        if let seconds = try? await AVURLAsset(url: resolved).load(.duration).seconds, seconds.isFinite, seconds > 0 {
            durations[key] = seconds
        }
    }

    /// Starts `url` as `key`, stopping whatever else plays.
    func start(key: String, url: URL) {
        stopPlayback()
        activeKey = key
        let player = AVPlayer(url: url)
        self.player = player
        progress = 0
        prepare()
        player.play()
        isPlaying = true
        ticker = Task { [weak self, weak player] in
            if let seconds = try? await player?.currentItem?.asset.load(.duration).seconds, seconds.isFinite, seconds > 0 {
                self?.durations[key] = seconds
            }
            while !Task.isCancelled {
                guard let self, let player else { return }
                self.progress = max(player.currentTime().seconds, 0)
                if self.isPlaying, let length = self.durations[key], length > 0, self.progress >= length - 0.05 {
                    self.isPlaying = false
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    private func resume() {
        prepare()
        player?.play()
        isPlaying = true
    }

    /// Stops and forgets the active item (leaving the request, or another item starting).
    func stop() {
        stopPlayback()
        activeKey = nil
    }

    private func stopPlayback() {
        ticker?.cancel()
        ticker = nil
        player?.pause()
        player = nil
        isPlaying = false
        progress = 0
    }

    /// "1:05" for 65 seconds.
    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let s = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Play or pause one audio item in place: a round button with a thin progress ring. It takes the
/// tap itself, so it does not open or choose the item it sits on.
struct ReviewAudioButton: View {
    @Environment(ReviewAudioPlayer.self) private var audio
    let key: String
    let url: URL?
    let fallback: () async -> URL?
    var size: CGFloat = 40

    var body: some View {
        let playing = audio.isPlaying(key)
        Button {
            Task { await audio.toggle(key: key, url: url, fallback: fallback) }
        } label: {
            ZStack {
                Circle().fill(.regularMaterial)
                Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2.5)
                Circle().trim(from: 0, to: audio.fraction(key))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .offset(x: playing ? 0 : size * 0.03)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playing ? "Pause" : "Play")
        .accessibilityIdentifier("reviewAudioPlay")
        .task(id: key) { await audio.loadDuration(key: key, url: url, fallback: fallback) }
    }
}

/// An item's length ("0:12"), or where it is while it is the active one ("0:03 / 0:12").
struct ReviewAudioTimeLabel: View {
    @Environment(ReviewAudioPlayer.self) private var audio
    let key: String

    var body: some View {
        if let length = audio.durations[key] {
            Text(audio.isActive(key) ? "\(ReviewAudioPlayer.time(audio.progress)) / \(ReviewAudioPlayer.time(length))"
                                     : ReviewAudioPlayer.time(length))
                .monospacedDigit()
        }
    }
}

enum ReviewAudioKey {
    /// One id per audio item across requests, so two requests that both have a "take-1" differ.
    static func make(_ request: ReviewRequest, _ item: ReviewItem) -> String { "\(request.folder)/\(item.id)" }
}

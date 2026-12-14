import AVKit
import GitKanbanKit
import GitKittieKit
import SwiftUI
import UniformTypeIdentifiers

/// A review video in its own window: the video with marks drawn over it, a transport bar, and the
/// annotations beside it (ReviewVideoAnnotator: pause, draw on the frame, play on, send with Ask
/// Changes); in the title bar a speed menu and Download. Sized to the video's proportions plus the
/// annotation panel. One window per video; clicking the video again brings it forward.
@MainActor
final class ReviewVideoWindow: NSWindowController, NSWindowDelegate {
    private static var open: [String: ReviewVideoWindow] = [:]
    /// Room around the video: the annotation panel beside it and the transport bar under it.
    private static let panelWidth: CGFloat = 281
    private static let transportHeight: CGFloat = 76
    private let key: String
    private let player: AVPlayer

    /// `source` plays the video; `download` gives a local copy to save (nil: `source` is fetched).
    static func show(key: String, title: String, fileName: String, source: URL, request: ReviewRequest,
                     item: ReviewItem, model: AppModel, download: @escaping () async -> URL?) {
        if let existing = open[key] {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let player = AVPlayer(url: source)
        let visible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let start = contentSize(video: ReviewVideoLayout.windowSize(natural: .zero, visible: room(in: visible)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: start),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.subtitle = fileName
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.backgroundColor = .black
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentMinSize = NSSize(width: 720, height: 460)
        let annotator = ReviewVideoAnnotator(request: request, item: item, player: player,
                                             onSent: { [weak window] in window?.close() })
            .environment(model)
        window.contentView = NSHostingView(rootView: annotator)

        let bar = NSTitlebarAccessoryViewController()
        bar.layoutAttribute = .trailing
        bar.view = NSHostingView(rootView: ReviewVideoBar(player: player, source: source, fileName: fileName, download: download))
        window.addTitlebarAccessoryViewController(bar)

        let controller = ReviewVideoWindow(window: window, key: key, player: player)
        window.delegate = controller
        open[key] = controller
        window.center()
        controller.showWindow(nil)
        player.play()

        Task { [weak window] in
            guard let natural = await ReviewVideoClock.naturalSize(of: player.currentItem?.asset), let window else { return }
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
            let size = contentSize(video: ReviewVideoLayout.windowSize(natural: natural, visible: room(in: visible)))
            let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
            window.setContentSize(size)
            window.setFrameOrigin(CGPoint(x: center.x - window.frame.width / 2, y: center.y - window.frame.height / 2))
        }
    }

    /// The screen less the panel and the bar, which the video shares the window with.
    private static func room(in visible: CGSize) -> CGSize {
        CGSize(width: max(320, visible.width - panelWidth / 0.85), height: max(180, visible.height - transportHeight / 0.85))
    }

    private static func contentSize(video: CGSize) -> CGSize {
        CGSize(width: max(720, video.width + panelWidth), height: max(460, video.height + transportHeight))
    }

    private init(window: NSWindow, key: String, player: AVPlayer) {
        self.key = key
        self.player = player
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func windowWillClose(_ notification: Notification) {
        player.pause()
        Self.open.removeValue(forKey: key)
    }

    /// Ask where to save the video, then copy it there: from the local copy `local` gives when
    /// there is one, otherwise downloaded from `source`.
    static func save(fileName: String, local: () async -> URL?, source: URL) async throws -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        if let type = UTType(filenameExtension: (fileName as NSString).pathExtension) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return nil }
        let manager = FileManager.default
        let local = await local()
        let from: URL
        var downloaded = false
        if let local {
            from = local
        } else if source.isFileURL {
            from = source
        } else {
            let (file, response) = try await URLSession.shared.download(from: source)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? manager.removeItem(at: file)
                throw URLError(.badServerResponse)
            }
            from = file
            downloaded = true
        }
        if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
        if downloaded { try manager.moveItem(at: from, to: target) } else { try manager.copyItem(at: from, to: target) }
        return target
    }
}

/// The title bar's speed menu and Download button.
private struct ReviewVideoBar: View {
    let player: AVPlayer
    let source: URL
    let fileName: String
    let download: () async -> URL?
    @State private var speed: Float = 1
    @State private var state: SaveState = .idle

    enum SaveState: Equatable { case idle, saving, saved(URL), failed(String) }

    var body: some View {
        HStack(spacing: 8) {
            Picker("Speed", selection: $speed) {
                ForEach(ReviewVideoLayout.speeds, id: \.self) { Text(ReviewVideoLayout.speedName($0)).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .help("Playback speed")
            .accessibilityIdentifier("reviewVideoSpeed")

            switch state {
            case .saving:
                ProgressView().controlSize(.small).frame(width: 24)
            case .saved(let url):
                Button("Show in Finder", systemImage: "checkmark.circle.fill") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.green)
                .help("Saved. Show in Finder")
            case .idle, .failed:
                Button("Download", systemImage: "arrow.down.circle") { save() }
                    .help(state == .idle ? "Download the video" : failureText)
                    .accessibilityIdentifier("reviewVideoDownload")
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .onChange(of: speed) { _, rate in
            player.defaultRate = rate
            if player.rate != 0 { player.rate = rate }
        }
        .onReceive(player.publisher(for: \.rate)) { rate in
            // The player's own speed menu (in its controls) changes the rate too.
            if rate > 0, rate != speed, ReviewVideoLayout.speeds.contains(rate) { speed = rate }
        }
    }

    private var failureText: String {
        if case .failed(let message) = state { return "Could not save: \(message). Click to try again." }
        return ""
    }

    private func save() {
        state = .saving
        Task {
            do {
                if let url = try await ReviewVideoWindow.save(fileName: fileName, local: download, source: source) {
                    state = .saved(url)
                } else {
                    state = .idle
                }
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

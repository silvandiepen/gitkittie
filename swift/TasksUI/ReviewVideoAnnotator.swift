import AVFoundation
import GitKanbanKit
import GitKittieKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Drawing on a review video: pause on a moment, draw on it with the image mark-up tools, add a
/// note, play on. Each annotation keeps its time and its marks in positions on the video frame,
/// shows over the video around its time, and is listed to jump back to, edit or delete. Ask
/// Changes sends them with the reply: per annotation the time, the note, the marks in words and
/// the frame with the marks drawn on it (`ReviewVideoAnnotation`). The Mac shows it in the video's
/// window, the iPhone and iPad full screen.
struct ReviewVideoAnnotator: View {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    let item: ReviewItem
    let player: AVPlayer
    /// A close button of its own, for where there is no window to close (iPhone, iPad).
    var onClose: (() -> Void)?
    /// The changes reply was written (or chosen, in a request with several things to answer).
    var onSent: () -> Void = {}

    @State private var clock: ReviewVideoClock
    @State private var annotations = ReviewVideoAnnotations()
    @State private var loaded = false
    @State private var editing: Editing?
    @State private var marks: [ReviewMarkupItem] = []
    @State private var note = ""
    @State private var comment = ""
    @State private var selected: UUID?
    @State private var preparing = false
    @State private var sending = false
    @State private var failure: String?
    @FocusState private var typing: Field?
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var compact: Bool { sizeClass == .compact }
    #else
    private var compact: Bool { false }
    #endif

    private enum Field { case note, comment }

    /// The annotation being drawn, on the still frame at its time.
    private struct Editing {
        var id: UUID
        var time: Double
        var frame: ReviewMarkupImage
        var isNew: Bool
    }

    init(request: ReviewRequest, item: ReviewItem, player: AVPlayer,
         onClose: (() -> Void)? = nil, onSent: @escaping () -> Void = {}) {
        self.request = request
        self.item = item
        self.player = player
        self.onClose = onClose
        self.onSent = onSent
        _clock = State(initialValue: ReviewVideoClock(player: player))
    }

    private var readOnly: Bool { model.isReadOnly(request) }

    private var canSend: Bool {
        !sending && editing == nil && !readOnly
            && (!annotations.isEmpty || !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        Group {
            if compact {
                VStack(spacing: 0) {
                    mainColumn
                    Divider()
                    sidebar.frame(maxHeight: editing == nil ? 260 : 0)
                }
            } else {
                HStack(spacing: 0) {
                    mainColumn
                    Divider()
                    sidebar.frame(width: 280)
                }
            }
        }
        .background(Color.black)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let onClose { header(close: onClose) }
        }
        .task {
            if !loaded {
                annotations = model.videoAnnotations(request, item: item)
                loaded = true
            }
            await clock.start()
        }
        .onDisappear {
            clock.stop()
            player.pause()
        }
        .onChange(of: annotations) { _, now in
            if loaded { model.setVideoAnnotations(now, request: request, item: item) }
        }
    }

    // MARK: Layout

    private func header(close: @escaping () -> Void) -> some View {
        HStack {
            Button("Close", action: close)
                .disabled(sending)
                .accessibilityIdentifier("reviewVideoClose")
            Spacer()
            Text(item.id).font(.headline).lineLimit(1)
            Spacer()
            Text(annotations.isEmpty ? "" : "\(annotations.count) annotated")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var mainColumn: some View {
        VStack(spacing: 0) {
            if let editing {
                drawingPane(editing)
            } else {
                playerPane
            }
            transport
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var shown: [ReviewVideoAnnotation] {
        annotations.shown(at: clock.playhead)
    }

    private var playerPane: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let picture = ReviewVideoFrame.fittedRect(natural: clock.natural, in: bounds)
            ZStack(alignment: .topLeading) {
                Color.black
                ReviewPlayerSurface(player: player)
                if clock.natural != .zero {
                    ForEach(shown) { annotation in
                        ReviewMarkupLayer(items: annotation.items)
                            .frame(width: picture.width, height: picture.height)
                            .position(x: picture.midX, y: picture.midY)
                    }
                    if !shown.isEmpty {
                        shownNotes
                            .frame(maxWidth: max(0, picture.width - 16), alignment: .leading)
                            .offset(x: picture.minX + 8, y: picture.minY + 8)
                    }
                }
                if preparing {
                    ProgressView().tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { togglePlay() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Video \(item.id)")
        .accessibilityValue("\(ReviewVideoTime.label(clock.playhead)), \(clock.playing ? "playing" : "paused")")
        .accessibilityAddTraits(.startsMediaSession)
        .accessibilityAction { togglePlay() }
        .accessibilityIdentifier("reviewVideoPlayer")
    }

    /// The time and note of the annotations showing now, over the picture's top left corner.
    private var shownNotes: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(shown) { annotation in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "pencil.tip.crop.circle")
                    Text(annotation.timeLabel).monospacedDigit().fontWeight(.semibold)
                    if !annotation.trimmedNote.isEmpty {
                        Text(annotation.trimmedNote).lineLimit(2)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .allowsHitTesting(false)
        .accessibilityIdentifier("reviewVideoShownAnnotations")
    }

    private func drawingPane(_ editing: Editing) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    drawingTitle(editing)
                    Spacer(minLength: 8)
                    drawingButtons(editing)
                }
                VStack(alignment: .leading, spacing: 6) {
                    drawingTitle(editing)
                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        drawingButtons(editing)
                    }
                }
            }
            ReviewImageFeedback(request: request, item: item, frame: editing.frame, marks: $marks)
                .id(editing.id)
            TextField("Note for this moment (optional)", text: $note, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
                .focused($typing, equals: .note)
                .accessibilityIdentifier("reviewVideoAnnotationNote")
        }
        .padding(10)
        .background(.background)
    }

    private func drawingTitle(_ editing: Editing) -> some View {
        Label("\(editing.isNew ? "New annotation" : "Annotation") at \(ReviewVideoTime.label(editing.time))",
              systemImage: "pencil.tip.crop.circle")
            .font(.headline)
            .lineLimit(1)
            .accessibilityIdentifier("reviewVideoAnnotationTitle")
    }

    private func drawingButtons(_ editing: Editing) -> some View {
        HStack(spacing: 8) {
            Button("Cancel", role: .cancel) { finishEditing() }
                .accessibilityIdentifier("reviewVideoAnnotationCancel")
            Button("Save") { save(thenPlay: false) }
                .accessibilityIdentifier("reviewVideoAnnotationSave")
            Button("Save and Play", systemImage: "play.fill") { save(thenPlay: true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("reviewVideoAnnotationSaveAndPlay")
                .help("Save the annotation and play on (Command-Return)")
        }
        .fixedSize()
    }

    // MARK: Transport

    private var transport: some View {
        VStack(spacing: 6) {
            timeline
            HStack(spacing: 12) {
                Button(clock.playing ? "Pause" : "Play", systemImage: clock.playing ? "pause.fill" : "play.fill") { togglePlay() }
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .frame(width: 30)
                    .shortcut(.space, modifiers: [], enabled: typing == nil && editing == nil)
                    .accessibilityIdentifier("reviewVideoPlayPause")
                    .help(clock.playing ? "Pause (Space)" : "Play (Space)")
                Button("Previous Frame", systemImage: "backward.frame") { step(-1) }
                    .labelStyle(.iconOnly)
                    .shortcut(.leftArrow, modifiers: [], enabled: typing == nil && editing == nil)
                    .accessibilityIdentifier("reviewVideoPreviousFrame")
                    .help("Previous frame (Left Arrow)")
                Button("Next Frame", systemImage: "forward.frame") { step(1) }
                    .labelStyle(.iconOnly)
                    .shortcut(.rightArrow, modifiers: [], enabled: typing == nil && editing == nil)
                    .accessibilityIdentifier("reviewVideoNextFrame")
                    .help("Next frame (Right Arrow)")
                Text("\(ReviewVideoTime.label(clock.playhead)) / \(ReviewVideoTime.label(clock.duration))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityIdentifier("reviewVideoTime")
                Spacer(minLength: 0)
                Button(compact ? "Annotate" : "Pause and Annotate", systemImage: "pencil.tip.crop.circle.badge.plus") {
                    Task { await annotateHere() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(preparing || readOnly)
                .shortcut("a", modifiers: [], enabled: typing == nil && editing == nil)
                .accessibilityIdentifier("reviewVideoAnnotate")
                .help(readOnly ? "This review is someone else’s to answer" : "Pause and draw on this frame (A)")
            }
            .buttonStyle(.borderless)
            .disabled(editing != nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// The scrubber, with a tick at each annotation's time.
    private var timeline: some View {
        let length = max(clock.duration, 0.1)
        return Slider(value: Binding(get: { min(clock.playhead, length) }, set: { seek(to: $0) }), in: 0...length)
            .controlSize(.small)
            .disabled(editing != nil || clock.duration <= 0)
            .overlay {
                GeometryReader { geometry in
                    ForEach(annotations.annotations) { annotation in
                        Capsule()
                            .fill(annotation.id == selected ? Color.accentColor : Color.orange)
                            .frame(width: 3, height: 12)
                            .position(x: 8 + (geometry.size.width - 16) * min(1, annotation.time / length),
                                      y: geometry.size.height / 2)
                    }
                }
                .allowsHitTesting(false)
            }
            .accessibilityLabel("Position")
            .accessibilityValue(ReviewVideoTime.label(clock.playhead))
            .accessibilityIdentifier("reviewVideoScrubber")
    }

    // MARK: List and send

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Annotations").font(.headline)
                Spacer()
                if !annotations.isEmpty {
                    Text("\(annotations.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            if annotations.isEmpty {
                Text("Pause on a moment and choose Annotate to draw on it. Your drawings are sent with Ask Changes, each with its time.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(annotations.annotations) { annotation in row(annotation) }
                    }
                    .padding(.horizontal, 8)
                }
                .accessibilityIdentifier("reviewVideoAnnotationList")
            }
            Divider()
            sendArea
        }
        .background(.background)
    }

    private func row(_ annotation: ReviewVideoAnnotation) -> some View {
        let current = selected == annotation.id
        let markCount = annotation.items.count
        return HStack(alignment: .top, spacing: 8) {
            Button { jump(to: annotation) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(annotation.timeLabel)
                        .font(.callout.monospacedDigit().weight(.semibold))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(annotation.trimmedNote.isEmpty ? "No note" : annotation.trimmedNote)
                            .foregroundStyle(annotation.trimmedNote.isEmpty ? .secondary : .primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(markCount == 1 ? "1 mark" : "\(markCount) marks")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Annotation at \(annotation.timeLabel): \(annotation.trimmedNote.isEmpty ? "no note" : annotation.trimmedNote), \(markCount) marks")
            .accessibilityHint("Shows this moment")
            .accessibilityIdentifier("reviewVideoAnnotation-\(annotation.timeLabel)")
            Button("Edit", systemImage: "pencil") { Task { await edit(annotation) } }
                .labelStyle(.iconOnly)
                .disabled(editing != nil || preparing)
                .accessibilityIdentifier("reviewVideoAnnotationEdit")
                .help("Edit this annotation")
            Button("Delete", systemImage: "trash", role: .destructive) { delete(annotation) }
                .labelStyle(.iconOnly)
                .disabled(editing?.id == annotation.id)
                .accessibilityIdentifier("reviewVideoAnnotationDelete")
                .help("Delete this annotation")
        }
        .buttonStyle(.borderless)
        .padding(8)
        .background(current ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button("Show", systemImage: "eye") { jump(to: annotation) }
            Button("Edit", systemImage: "pencil") { Task { await edit(annotation) } }
                .disabled(editing != nil)
            Button("Delete", systemImage: "trash", role: .destructive) { delete(annotation) }
        }
    }

    private var sendArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Comment (optional with annotations)", text: $comment, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .focused($typing, equals: .comment)
                .accessibilityIdentifier("reviewVideoComment")
            if let failure {
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("reviewVideoError")
            }
            if readOnly, let notice = model.readOnlyNotice(request) {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            HStack {
                if sending { ProgressView().controlSize(.small) }
                Spacer()
                Button("Ask Changes") { Task { await send() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
                    .accessibilityIdentifier("reviewVideoSend")
                    .help(annotations.isEmpty ? "Send the comment as a changes reply"
                          : "Send the comment and the \(annotations.count == 1 ? "annotation" : "\(annotations.count) annotations") as a changes reply")
            }
        }
        .padding(12)
    }

    // MARK: Playing

    private func togglePlay() {
        guard editing == nil else { return }
        if clock.playing {
            player.pause()
        } else {
            if clock.duration > 0, clock.playhead >= clock.duration - 0.05 { seek(to: 0) }
            player.play()
        }
    }

    private func step(_ frames: Int) {
        player.pause()
        player.currentItem?.step(byCount: frames)
    }

    private func seek(to seconds: Double) {
        clock.playhead = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func jump(to annotation: ReviewVideoAnnotation) {
        guard editing == nil else { return }
        selected = annotation.id
        player.pause()
        seek(to: annotation.time)
    }

    // MARK: Annotating

    private func annotateHere() async {
        guard editing == nil, !preparing else { return }
        player.pause()
        let time = max(0, player.currentTime().seconds.isFinite ? player.currentTime().seconds : clock.playhead)
        await beginEditing(ReviewVideoAnnotation(time: time), isNew: true)
    }

    private func edit(_ annotation: ReviewVideoAnnotation) async {
        guard editing == nil, !preparing else { return }
        player.pause()
        seek(to: annotation.time)
        await beginEditing(annotation, isNew: false)
    }

    private func beginEditing(_ annotation: ReviewVideoAnnotation, isNew: Bool) async {
        guard let asset = player.currentItem?.asset else {
            failure = "The video isn’t loaded yet."
            return
        }
        preparing = true
        defer { preparing = false }
        do {
            let image = try await ReviewVideoFrameGrabber.frame(of: asset, at: annotation.time)
            failure = nil
            marks = annotation.items
            note = annotation.note
            selected = annotation.id
            editing = Editing(id: annotation.id, time: annotation.time,
                              frame: ReviewMarkupImage(bitmap: image, pixelSize: CGSize(width: image.width, height: image.height)),
                              isNew: isNew)
        } catch {
            failure = "Couldn’t take the frame at \(annotation.timeLabel): \(error.localizedDescription)"
        }
    }

    private func save(thenPlay: Bool) {
        guard let editing else { return }
        annotations.save(ReviewVideoAnnotation(id: editing.id, time: editing.time, note: note, items: marks))
        finishEditing()
        if thenPlay { player.play() }
    }

    private func finishEditing() {
        typing = nil
        editing = nil
        marks = []
        note = ""
    }

    private func delete(_ annotation: ReviewVideoAnnotation) {
        annotations.remove(annotation.id)
        if selected == annotation.id { selected = nil }
    }

    // MARK: Sending

    private func send() async {
        guard canSend else { return }
        sending = true
        failure = nil
        defer { sending = false }
        var attachments: [ReviewVideoAnnotationAttachment] = []
        if !annotations.isEmpty {
            guard let asset = player.currentItem?.asset else {
                failure = "The video isn’t loaded yet."
                return
            }
            for annotation in annotations.annotations {
                let frame: CGImage
                do {
                    frame = try await ReviewVideoFrameGrabber.frame(of: asset, at: annotation.time)
                } catch {
                    failure = "Couldn’t take the frame at \(annotation.timeLabel): \(error.localizedDescription)"
                    return
                }
                guard let png = ReviewMarkupPicture.png(image: frame, items: annotation.items) else {
                    failure = "Couldn’t draw the annotation at \(annotation.timeLabel)."
                    return
                }
                attachments.append(ReviewVideoAnnotationAttachment(annotation: annotation, png: png))
            }
        }
        let live = model.reviewRequest(request.ref) ?? request
        let current = live.items.first { $0.id == item.id } ?? item
        // A comment typed in the file's field and not sent rides along, as with every decision.
        let combined = ReviewDraftNotes.combine(comment, ReviewDraftNotes.shared.text(request: live, item: current))
        let sent = await model.submitDecision(live, item: current, status: .changesRequested, comment: combined,
                                              videoAnnotations: attachments)
        guard sent else {
            failure = model.errorMessage ?? "Couldn’t send the review feedback."
            return
        }
        ReviewDraftNotes.shared.clear(request: live, id: current.id)
        comment = ""
        onSent()
    }
}

// MARK: - Playback

/// The player's time, state and picture size, for SwiftUI.
@MainActor @Observable
final class ReviewVideoClock {
    let player: AVPlayer
    var playhead: Double = 0
    var playing = false
    var duration: Double = 0
    /// The picture's size as it is shown (rotation applied); zero until known.
    var natural: CGSize = .zero

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var rateObservation: NSKeyValueObservation?

    init(player: AVPlayer) { self.player = player }

    func start() async {
        if timeObserver == nil {
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
                MainActor.assumeIsolated {
                    guard let self, time.seconds.isFinite else { return }
                    self.playhead = time.seconds
                }
            }
            rateObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                let playing = player.timeControlStatus != .paused
                Task { @MainActor in self?.playing = playing }
            }
        }
        guard let asset = player.currentItem?.asset else { return }
        if let seconds = try? await asset.load(.duration).seconds, seconds.isFinite { duration = seconds }
        natural = await Self.naturalSize(of: asset) ?? .zero
    }

    func stop() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        rateObservation?.invalidate()
        rateObservation = nil
    }

    /// The video's displayed size: its track's size with the rotation it is recorded with.
    nonisolated static func naturalSize(of asset: AVAsset?) async -> CGSize? {
        guard let asset, let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let shown = size.applying(transform)
        return CGSize(width: abs(shown.width), height: abs(shown.height))
    }
}

/// The frame of a video at an exact time, upright, as a picture to draw on and to send.
enum ReviewVideoFrameGrabber {
    static let maxPixel: CGFloat = 2400

    static func frame(of asset: AVAsset, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        return try await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 600)).image
    }
}

/// The video's picture, without the system's controls, so marks can be drawn exactly over it.
/// It fits the picture into its bounds as `ReviewVideoFrame.fittedRect` does.
#if os(macOS)
struct ReviewPlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class Surface: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.black.cgColor
            layer = playerLayer
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    }
}
#else
struct ReviewPlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

        override init(frame: CGRect) {
            super.init(frame: frame)
            playerLayer.videoGravity = .resizeAspect
            backgroundColor = .black
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    }
}
#endif

private extension View {
    /// A keyboard shortcut that is left off while it would clash with typing or drawing.
    @ViewBuilder
    func shortcut(_ key: KeyEquivalent, modifiers: EventModifiers, enabled: Bool) -> some View {
        if enabled { keyboardShortcut(key, modifiers: modifiers) } else { self }
    }
}

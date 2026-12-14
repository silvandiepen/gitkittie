import Foundation
import GitKittieKit
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Drawings on a review video, each at a moment of it.
//
// The reviewer pauses the video, draws on the frame with the image markup tools, adds a note
// and plays on. An annotation is the time (seconds from the start) and the marks, kept in the
// same normalized positions as image markup (0...1 of the video frame's width and height, origin
// top left), so it stays on the same spot at every window size and on every device.
//
// What reaches the agent is one comment per annotation on the video's item: the text written by
// `commentText` (time, note and every mark's position in words) and, as the comment's image, a
// PNG of the frame at that time with the marks drawn on it. `ReviewVideoAnnotation.parse` reads
// such a comment back, which is how `AgentReviews` hands it to an agent as structured data.

/// "m:ss.s" (or "h:mm:ss.s" from an hour) for a time in a video.
public enum ReviewVideoTime {
    public static func label(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds.isFinite ? seconds : 0) * 10).rounded())
        let hours = tenths / 36_000
        let minutes = (tenths / 600) % 60
        let secs = (tenths / 10) % 60
        let tenth = tenths % 10
        let rest = String(format: "%02d.%d", secs, tenth)
        return hours > 0 ? String(format: "%d:%02d:", hours, minutes) + rest : "\(minutes):" + rest
    }
}

/// One drawing on a review video at one moment.
public struct ReviewVideoAnnotation: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// Seconds from the start of the video.
    public var time: Double
    public var note: String
    /// The marks, normalized to the video frame.
    public var items: [ReviewMarkupItem]

    public init(id: UUID = UUID(), time: Double, note: String = "", items: [ReviewMarkupItem] = []) {
        self.id = id
        self.time = max(0, time)
        self.note = note
        self.items = items
    }

    private enum CodingKeys: String, CodingKey { case id, time, note, items }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        time = max(0, try values.decode(Double.self, forKey: .time))
        note = try values.decodeIfPresent(String.self, forKey: .note) ?? ""
        // Marks of a kind this version does not know are skipped, as in image markup.
        items = try values.decodeIfPresent(ReviewMarkupDocument.self, forKey: .items)?.items ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(time, forKey: .time)
        try values.encode(note, forKey: .note)
        try values.encode(ReviewMarkupDocument(items: items), forKey: .items)
    }

    /// "0:12.4".
    public var timeLabel: String { ReviewVideoTime.label(time) }

    public var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Nothing drawn and nothing said: not worth keeping.
    public var isEmpty: Bool { items.isEmpty && trimmedNote.isEmpty }

    /// How long around its time an annotation shows while the video plays.
    public static let showFor: Double = 2

    /// Whether it shows at `playhead`: from its time for `showFor` seconds, and a frame either
    /// side of its time so a pause on it (or a seek to it that lands a frame short) shows it.
    public func isShown(at playhead: Double, window: Double = Self.showFor) -> Bool {
        playhead >= time - 0.05 && playhead <= time + window
    }

    // MARK: What the agent reads

    static let header = "Video annotation at "
    static let marksHeader = "Marks on the frame (left and top as % of the video frame):"

    /// The comment sent for this annotation:
    ///
    ///     Video annotation at 0:12.4 (12.400 s)
    ///     The button jumps here.
    ///
    ///     Marks on the frame (left and top as % of the video frame):
    ///     1. Red arrow from left 20.0%, top 30.0% to left 45.0%, top 50.0%
    public var commentText: String {
        var text = Self.header + "\(timeLabel) (\(String(format: "%.3f", time)) s)"
        if !trimmedNote.isEmpty { text += "\n" + trimmedNote }
        let lines = markLines
        if !lines.isEmpty { text += "\n\n" + Self.marksHeader + "\n" + lines.joined(separator: "\n") }
        return text
    }

    /// One line per mark, numbered in drawing order.
    public var markLines: [String] {
        var pin = 0
        return items.enumerated().map { index, item in
            if item.kind == .pin { pin += 1 }
            return "\(index + 1). " + Self.describe(item, pinNumber: pin)
        }
    }

    static func describe(_ item: ReviewMarkupItem, pinNumber: Int) -> String {
        let ink = item.color.prefix(1).uppercased() + item.color.dropFirst()
        func spot(_ point: ReviewMarkupPoint) -> String {
            "left \(percent(point.x)), top \(percent(point.y))"
        }
        let first = item.points.first.map(spot) ?? "?"
        let second = item.points.count > 1 ? spot(item.points[1]) : first
        switch item.kind {
        case .stroke:
            let xs = item.points.map(\.x), ys = item.points.map(\.y)
            let box = "left \(percent(xs.min() ?? 0))–\(percent(xs.max() ?? 0)), top \(percent(ys.min() ?? 0))–\(percent(ys.max() ?? 0))"
            let last = item.points.last.map(spot) ?? first
            return "\(ink) freehand line from \(first) to \(last), within \(box)"
        case .line: return "\(ink) line from \(first) to \(second)"
        case .arrow: return "\(ink) arrow from \(first) to \(second)"
        case .rectangle: return "\(ink) rectangle from \(first) to \(second)"
        case .ellipse: return "\(ink) ellipse from \(first) to \(second)"
        case .text: return "\(ink) label \"\(item.text ?? "")\" at \(first)"
        case .pin:
            let note = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(ink) pin \(pinNumber) at \(first)" + (note.isEmpty ? "" : ": \(note)")
        }
    }

    static func percent(_ value: Double) -> String { String(format: "%.1f%%", value * 100) }

    /// What a comment written by `commentText` says, or nil for any other comment.
    public struct Reading: Equatable, Sendable {
        public var time: Double
        public var timeLabel: String
        public var note: String
        public var marks: [String]
    }

    public static func parse(_ comment: String) -> Reading? {
        let lines = comment.components(separatedBy: "\n")
        guard let first = lines.first, first.hasPrefix(header),
              let open = first.lastIndex(of: "("), first.hasSuffix(" s)") else { return nil }
        let label = first[first.index(first.startIndex, offsetBy: header.count)..<open]
            .trimmingCharacters(in: .whitespaces)
        let number = first[first.index(after: open)..<first.index(first.endIndex, offsetBy: -3)]
        guard let time = Double(number), time.isFinite, !label.isEmpty else { return nil }
        let rest = Array(lines.dropFirst())
        let split = rest.firstIndex(of: marksHeader)
        let noteLines = split.map { Array(rest[..<$0]) } ?? rest
        let marks = split.map { rest[($0 + 1)...].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } } ?? []
        return Reading(time: time, timeLabel: label,
                       note: noteLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
                       marks: marks)
    }
}

/// All the annotations on one video, in time order.
public struct ReviewVideoAnnotations: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public private(set) var annotations: [ReviewVideoAnnotation]

    public init(_ annotations: [ReviewVideoAnnotation] = []) {
        version = Self.currentVersion
        self.annotations = Self.ordered(annotations)
    }

    private enum CodingKeys: String, CodingKey { case version, annotations }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        annotations = Self.ordered(try values.decodeIfPresent([ReviewVideoAnnotation].self, forKey: .annotations) ?? [])
    }

    private static func ordered(_ list: [ReviewVideoAnnotation]) -> [ReviewVideoAnnotation] {
        list.enumerated().sorted { a, b in
            a.element.time != b.element.time ? a.element.time < b.element.time : a.offset < b.offset
        }.map(\.element)
    }

    public var isEmpty: Bool { annotations.isEmpty }
    public var count: Int { annotations.count }

    /// Add an annotation, or replace the one with its id; an empty one is removed instead.
    public mutating func save(_ annotation: ReviewVideoAnnotation) {
        annotations.removeAll { $0.id == annotation.id }
        if !annotation.isEmpty { annotations = Self.ordered(annotations + [annotation]) }
    }

    public mutating func remove(_ id: UUID) {
        annotations.removeAll { $0.id == id }
    }

    public func annotation(_ id: UUID) -> ReviewVideoAnnotation? { annotations.first { $0.id == id } }

    /// The annotations whose marks show at `playhead`.
    public func shown(at playhead: Double, window: Double = ReviewVideoAnnotation.showFor) -> [ReviewVideoAnnotation] {
        annotations.filter { $0.isShown(at: playhead, window: window) }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }
}

/// Where the video's picture sits in a view that shows it whole (aspect fit), and positions on it.
public enum ReviewVideoFrame {
    /// The rectangle a video of `natural` size fills when fitted, centred, into `bounds`.
    public static func fittedRect(natural: CGSize, in bounds: CGRect) -> CGRect {
        guard natural.width > 0, natural.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / natural.width, bounds.height / natural.height)
        let size = CGSize(width: natural.width * scale, height: natural.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// A point in the view as a normalized position on the video frame, kept inside it.
    public static func normalized(_ point: CGPoint, in videoRect: CGRect) -> ReviewMarkupPoint {
        guard videoRect.width > 0, videoRect.height > 0 else { return ReviewMarkupPoint(x: 0, y: 0) }
        return ReviewMarkupPoint(x: max(0, min(1, (point.x - videoRect.minX) / videoRect.width)),
                                 y: max(0, min(1, (point.y - videoRect.minY) / videoRect.height)))
    }

    /// A normalized position on the video frame as a point in the view.
    public static func point(_ spot: ReviewMarkupPoint, in videoRect: CGRect) -> CGPoint {
        CGPoint(x: videoRect.minX + spot.x * videoRect.width, y: videoRect.minY + spot.y * videoRect.height)
    }
}

/// An annotation ready to send: the annotation and the PNG of its frame with the marks drawn on.
public struct ReviewVideoAnnotationAttachment: Sendable, Equatable {
    public let annotation: ReviewVideoAnnotation
    public let png: Data

    public init(annotation: ReviewVideoAnnotation, png: Data) {
        self.annotation = annotation
        self.png = png
    }

    static let videoOnly = "Video annotations can only be attached to a review video."
}

/// Which video a set of unsent annotations is on.
public struct ReviewVideoDraftKey: Hashable, Sendable {
    public var request: ReviewRef
    public var item: String

    public init(request: ReviewRef, item: String) {
        self.request = request
        self.item = item
    }
}

extension AppModel {
    /// The annotations drawn on a video and not sent yet.
    public func videoAnnotations(_ request: ReviewRequest, item: ReviewItem) -> ReviewVideoAnnotations {
        videoAnnotationDrafts[ReviewVideoDraftKey(request: request.ref, item: item.id)] ?? ReviewVideoAnnotations()
    }

    /// Keep the annotations drawn on a video until they are sent; an empty set is forgotten.
    public func setVideoAnnotations(_ annotations: ReviewVideoAnnotations, request: ReviewRequest, item: ReviewItem) {
        let key = ReviewVideoDraftKey(request: request.ref, item: item.id)
        videoAnnotationDrafts[key] = annotations.isEmpty ? nil : annotations
    }

    /// The annotations on these videos were written: nothing of them is left to send.
    func forgetVideoAnnotations(_ request: ReviewRequest, itemIDs: some Sequence<String>) {
        for id in itemIDs { videoAnnotationDrafts[ReviewVideoDraftKey(request: request.ref, item: id)] = nil }
    }
}

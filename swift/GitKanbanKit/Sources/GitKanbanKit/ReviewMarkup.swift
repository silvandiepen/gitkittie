import Foundation

// The reviewer's markup on a review image.
//
// What reaches the agent is a flattened PNG (`ReviewMarkupAttachment`) with the drawing, the text
// labels and the numbered pins burnt in, plus the pin notes written into the comment
// (`ReviewMarkupDocument.comment(note:)`). The structures here are the editable model behind it:
// every position is normalized (0...1 of the image width and height, origin top left), so the
// markup does not depend on the size it is shown at, and the model round-trips as JSON.

/// A position in an image, normalized: 0...1 across and down.
public struct ReviewMarkupPoint: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// One thing on the image: a freehand stroke, a shape, a text label or a numbered pin.
public struct ReviewMarkupItem: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Freehand: `points` is the smoothed path.
        case stroke
        /// `points` is `[from, to]`.
        case line, arrow, rectangle, ellipse
        /// A text label: `points[0]` is its top left corner, `text` what it says, `size` a multiplier.
        case text
        /// A numbered pin on a spot: `points[0]` is the spot, `text` the note. The number is the
        /// pin's place among the pins (see `ReviewMarkupDocument.pins`), so deleting one renumbers.
        case pin
    }

    public var id: UUID
    public var kind: Kind
    /// `red`, `orange`, `yellow`, `green`, `blue`, `white` or `black`.
    public var color: String
    /// `fine`, `regular` or `bold`.
    public var weight: String
    public var points: [ReviewMarkupPoint]
    public var text: String?
    /// Text size multiplier (labels only); 1 is the regular size.
    public var size: Double

    public init(id: UUID = UUID(), kind: Kind, color: String, weight: String = "regular",
                points: [ReviewMarkupPoint], text: String? = nil, size: Double = 1) {
        self.id = id
        self.kind = kind
        self.color = color
        self.weight = weight
        self.points = points
        self.text = text
        self.size = size
    }

    private enum CodingKeys: String, CodingKey { case id, kind, color, weight, points, text, size }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try values.decode(Kind.self, forKey: .kind)
        color = try values.decodeIfPresent(String.self, forKey: .color) ?? "red"
        weight = try values.decodeIfPresent(String.self, forKey: .weight) ?? "regular"
        points = try values.decodeIfPresent([ReviewMarkupPoint].self, forKey: .points) ?? []
        text = try values.decodeIfPresent(String.self, forKey: .text)
        size = try values.decodeIfPresent(Double.self, forKey: .size) ?? 1
    }

    /// The item moved by a normalized offset, held back so that none of it leaves the image.
    public func translated(dx: Double, dy: Double) -> ReviewMarkupItem {
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return self }
        let x = max(-minX, min(1 - maxX, dx))
        let y = max(-minY, min(1 - maxY, dy))
        var moved = self
        moved.points = points.map { ReviewMarkupPoint(x: $0.x + x, y: $0.y + y) }
        return moved
    }

    public static let textLimit = 80
    public static let sizeRange: ClosedRange<Double> = 0.4...5

    /// Line weight as a factor of the regular one.
    public var weightFactor: Double {
        switch weight {
        case "hairline": 0.2
        case "fine": 0.5
        case "bold": 1.8
        default: 1
        }
    }

    /// Labels and pins don't shrink below the Fine size: a hairline label would be unreadable.
    var labelWeightFactor: Double { max(0.5, weightFactor) }
}

// MARK: - Geometry

/// Sizes and hit areas, in the pixel space of the image (`size` is the image's width and height),
/// shared by the drawing, the eraser and the selection so they agree about where things are.
public enum ReviewMarkupGeometry {
    /// A point in the viewport as a spot on the picture, 0...1 across and down (the coordinates
    /// marks are kept in), given where the picture is drawn. nil when the point is outside it.
    /// Zoom and pan are in `imageRect`, so the same spot comes out at every zoom.
    public static func normalized(_ point: CGPoint, in imageRect: CGRect) -> CGPoint? {
        guard imageRect.width > 0, imageRect.height > 0, imageRect.contains(point) else { return nil }
        return CGPoint(x: (point.x - imageRect.minX) / imageRect.width, y: (point.y - imageRect.minY) / imageRect.height)
    }

    public static func lineWidth(_ item: ReviewMarkupItem, in size: CGSize) -> Double {
        max(0.35, min(size.width, size.height) * item.weightFactor * 0.008)
    }

    /// The font size of a label; shrunk when the label would be wider than the image.
    public static func fontSize(_ item: ReviewMarkupItem, in size: CGSize) -> Double {
        let natural = max(2, min(size.width, size.height) * item.labelWeightFactor * 0.05 * item.size)
        let width = estimatedWidth(item.text ?? "", fontSize: natural)
        let limit = size.width * 0.9
        return width > limit ? max(2, natural * limit / width) : natural
    }

    public static func labelPadding(fontSize: Double) -> Double { fontSize * 0.3 }

    private static func estimatedWidth(_ text: String, fontSize: Double) -> Double {
        Double(max(1, text.count)) * fontSize * 0.62 + fontSize * 0.6
    }

    /// The label's chip, inside the image.
    public static func labelRect(_ item: ReviewMarkupItem, in size: CGSize) -> CGRect {
        let font = fontSize(item, in: size)
        let width = estimatedWidth(item.text ?? "", fontSize: font)
        let height = font * 1.2 + labelPadding(fontSize: font) * 2
        let origin = item.points.first ?? ReviewMarkupPoint(x: 0, y: 0)
        return CGRect(x: max(0, min(origin.x * size.width, size.width - width)),
                      y: max(0, min(origin.y * size.height, size.height - height)),
                      width: width, height: height)
    }

    public static func pinRadius(in size: CGSize) -> Double { max(4, min(size.width, size.height) * 0.022) }

    /// The dot the user drags to resize a selected label.
    public static func handleRadius(in size: CGSize) -> Double { max(4, min(size.width, size.height) * 0.03) }

    public static func handleCenter(_ item: ReviewMarkupItem, in size: CGSize) -> CGPoint {
        let rect = labelRect(item, in: size)
        return CGPoint(x: rect.maxX, y: rect.maxY)
    }

    /// The size multiplier a label gets when its handle is dragged to `point` (pixel space).
    public static func size(forHandleAt point: CGPoint, of item: ReviewMarkupItem, in size: CGSize) -> Double {
        let origin = labelRect(item, in: size).origin
        let width = max(1, point.x - origin.x)
        let unit = estimatedWidth(item.text ?? "", fontSize: 1)
        let font = width / unit
        let base = max(2, min(size.width, size.height) * item.labelWeightFactor * 0.05)
        return min(ReviewMarkupItem.sizeRange.upperBound, max(ReviewMarkupItem.sizeRange.lowerBound, font / base))
    }

    /// Whether the item lies within `radius` of `point` (both in pixel space).
    public static func hits(_ item: ReviewMarkupItem, at point: CGPoint, radius: Double, in size: CGSize) -> Bool {
        let pixels = item.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
        guard let first = pixels.first else { return false }
        let reach = radius + lineWidth(item, in: size) / 2
        switch item.kind {
        case .pin:
            return hypot(point.x - first.x, point.y - first.y) <= pinRadius(in: size) + radius
        case .text:
            return labelRect(item, in: size).insetBy(dx: -radius, dy: -radius).contains(point)
        case .stroke:
            if pixels.count == 1 { return hypot(point.x - first.x, point.y - first.y) <= reach }
            return zip(pixels, pixels.dropFirst()).contains { distance(from: point, toSegment: $0, $1) <= reach }
        case .line, .arrow:
            guard pixels.count >= 2 else { return false }
            return distance(from: point, toSegment: pixels[0], pixels[1]) <= reach
        case .rectangle:
            guard pixels.count >= 2 else { return false }
            let rect = CGRect(x: pixels[0].x, y: pixels[0].y, width: pixels[1].x - pixels[0].x,
                              height: pixels[1].y - pixels[0].y).standardized
            let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                           CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
            return (0..<4).contains { distance(from: point, toSegment: corners[$0], corners[($0 + 1) % 4]) <= reach }
        case .ellipse:
            guard pixels.count >= 2 else { return false }
            let rect = CGRect(x: pixels[0].x, y: pixels[0].y, width: pixels[1].x - pixels[0].x,
                              height: pixels[1].y - pixels[0].y).standardized
            let a = max(0.5, rect.width / 2), b = max(0.5, rect.height / 2)
            let normalized = hypot((point.x - rect.midX) / a, (point.y - rect.midY) / b)
            return abs(normalized - 1) * min(a, b) <= reach
        }
    }

    /// The topmost item (the last drawn) within `radius` of `point`, whatever its kind.
    public static func topmost(in items: [ReviewMarkupItem], at point: CGPoint, radius: Double,
                               in size: CGSize) -> ReviewMarkupItem? {
        items.last { hits($0, at: point, radius: radius, in: size) }
    }

    /// The box around the item, in pixel space; what the selection outline and the action bar
    /// are placed against.
    public static func bounds(_ item: ReviewMarkupItem, in size: CGSize) -> CGRect {
        switch item.kind {
        case .text:
            return labelRect(item, in: size)
        case .pin:
            let r = pinRadius(in: size)
            let c = item.points.first.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) } ?? .zero
            return CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        default:
            let pixels = item.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            guard let first = pixels.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in pixels {
                minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            let pad = lineWidth(item, in: size) / 2
            return CGRect(x: minX - pad, y: minY - pad, width: maxX - minX + pad * 2, height: maxY - minY + pad * 2)
        }
    }

    /// The spots a selected item can be reshaped by dragging, in pixel space: a label's size
    /// handle, the two ends of a line, arrow or box.
    public static func handles(_ item: ReviewMarkupItem, in size: CGSize) -> [CGPoint] {
        switch item.kind {
        case .text:
            return [handleCenter(item, in: size)]
        case .line, .arrow, .rectangle, .ellipse:
            guard item.points.count >= 2 else { return [] }
            return item.points.prefix(2).map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
        case .stroke, .pin:
            return []
        }
    }

    static func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(point.x - a.x, point.y - a.y) }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        return hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy))
    }
}

// MARK: - Smoothing

/// Freehand strokes are filtered at draw time: a light low-pass pass takes out the jitter of the
/// hand, then points that lie on a straight run are dropped, so a stroke stores a few dozen
/// points, not every touch event. Drawn through the stored points with quadratic midpoints it
/// reads as a smooth line.
public enum ReviewMarkupSmoothing {
    /// How far (normalized) a dropped point may lie from the simplified line.
    public static let tolerance = 0.0007
    /// A stroke never keeps more points than this.
    public static let maxPoints = 240

    /// The stroke to store: relaxed, then simplified. Endpoints are kept and every point stays
    /// within the bounds of the input.
    public static func smoothed(_ points: [ReviewMarkupPoint]) -> [ReviewMarkupPoint] {
        guard points.count > 2 else { return points }
        var tolerance = Self.tolerance
        var result = simplified(relaxed(points), tolerance: tolerance)
        while result.count > maxPoints {
            tolerance *= 1.5
            result = simplified(relaxed(points), tolerance: tolerance)
        }
        return result
    }

    /// One pass of a 1-2-1 weighted average; the first and last points stay.
    public static func relaxed(_ points: [ReviewMarkupPoint]) -> [ReviewMarkupPoint] {
        guard points.count > 2 else { return points }
        var result = points
        for index in 1..<(points.count - 1) {
            result[index] = ReviewMarkupPoint(
                x: points[index - 1].x * 0.25 + points[index].x * 0.5 + points[index + 1].x * 0.25,
                y: points[index - 1].y * 0.25 + points[index].y * 0.5 + points[index + 1].y * 0.25)
        }
        return result
    }

    /// Ramer–Douglas–Peucker.
    public static func simplified(_ points: [ReviewMarkupPoint], tolerance: Double) -> [ReviewMarkupPoint] {
        guard points.count > 2 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var ranges = [(0, points.count - 1)]
        while let (low, high) = ranges.popLast() {
            guard high - low > 1 else { continue }
            var farthest = 0.0
            var split = low
            for index in (low + 1)..<high {
                let d = ReviewMarkupGeometry.distance(from: CGPoint(x: points[index].x, y: points[index].y),
                                                      toSegment: CGPoint(x: points[low].x, y: points[low].y),
                                                      CGPoint(x: points[high].x, y: points[high].y))
                if d > farthest { farthest = d; split = index }
            }
            if farthest > tolerance {
                keep[split] = true
                ranges.append((low, split))
                ranges.append((split, high))
            }
        }
        return points.indices.filter { keep[$0] }.map { points[$0] }
    }
}

// MARK: - Document

/// All the markup on one image.
public struct ReviewMarkupDocument: Codable, Equatable, Sendable {
    /// 1: strokes, shapes and text (the markup before labels and pins); 2: adds pins and label sizes.
    public static let currentVersion = 2

    public var version: Int
    public var items: [ReviewMarkupItem]

    public init(items: [ReviewMarkupItem] = []) {
        version = Self.currentVersion
        self.items = items
    }

    private enum CodingKeys: String, CodingKey { case version, items }

    /// Reads markup written by an older (no `version`, no sizes) or a newer app: items of a kind
    /// this version does not know are skipped instead of failing the whole document.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        var list = try values.nestedUnkeyedContainer(forKey: .items)
        var items: [ReviewMarkupItem] = []
        while !list.isAtEnd {
            if let item = try? list.decode(ReviewMarkupItem.self) { items.append(item) }
            else { _ = try? list.decode(Skipped.self) }
        }
        self.items = items
    }

    private struct Skipped: Decodable {}

    public var pins: [ReviewMarkupItem] { items.filter { $0.kind == .pin } }

    public var isEmpty: Bool { items.isEmpty }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }

    /// "1. Footer is clipped (left 32%, top 41%)", one line per pin, in number order. Empty
    /// without pins.
    public var pinLines: [String] {
        pins.enumerated().map { number, pin in
            let note = (pin.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let spot = pin.points.first.map {
                " (left \(Int(($0.x * 100).rounded()))%, top \(Int(($0.y * 100).rounded()))%)"
            } ?? ""
            return "\(number + 1). \(note.isEmpty ? "(no note)" : note)\(spot)"
        }
    }

    /// The comment sent with the marked-up image: the reviewer's note, then the pins as a
    /// numbered list the same numbers as the ones on the picture.
    public func comment(note: String) -> String {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = pinLines
        guard !lines.isEmpty else { return text }
        let list = "Pins on the image:\n" + lines.joined(separator: "\n")
        return text.isEmpty ? list : text + "\n\n" + list
    }
}

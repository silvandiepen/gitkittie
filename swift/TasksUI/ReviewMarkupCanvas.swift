import SwiftUI
import GitKanbanKit
import ImageIO
import UniformTypeIdentifiers

enum ReviewMarkupTool: String, CaseIterable {
    case hand, pen, eraser, text, pin, rectangle, ellipse, arrow, line

    var title: String {
        switch self {
        case .hand: "Pan"
        case .pen: "Freehand"
        case .eraser: "Eraser"
        case .text: "Text"
        case .pin: "Pin"
        case .rectangle: "Rectangle"
        case .ellipse: "Ellipse"
        case .arrow: "Arrow"
        case .line: "Line"
        }
    }

    var symbol: String {
        switch self {
        case .hand: "hand.raised"
        case .pen: "pencil.tip"
        case .eraser: "eraser"
        case .text: "textformat"
        case .pin: "mappin.and.ellipse"
        case .rectangle: "rectangle"
        case .ellipse: "oval"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        }
    }

    static let shapes: [Self] = [.rectangle, .ellipse, .arrow, .line]

    var kind: ReviewMarkupItem.Kind? {
        switch self {
        case .pen: .stroke
        case .rectangle: .rectangle
        case .ellipse: .ellipse
        case .arrow: .arrow
        case .line: .line
        case .text: .text
        case .pin: .pin
        case .hand, .eraser: nil
        }
    }
}

enum ReviewMarkupColor: String, CaseIterable {
    case red, orange, yellow, green, blue, white, black

    var color: Color {
        switch self {
        case .red: Color(red: 0.94, green: 0.22, blue: 0.26)
        case .orange: .orange
        case .yellow: .yellow
        case .green: Color(red: 0.08, green: 0.65, blue: 0.35)
        case .blue: Color(red: 0.09, green: 0.42, blue: 0.94)
        case .white: .white
        case .black: .black
        }
    }

    /// The one-tap swatches: what is good, what is bad, what is a note. Each has a glyph so
    /// the meaning never rests on colour alone.
    enum Meaning: CaseIterable {
        case good, bad, note

        var ink: ReviewMarkupColor {
            switch self {
            case .good: .green
            case .bad: .red
            case .note: .blue
            }
        }

        var title: String {
            switch self {
            case .good: "Good"
            case .bad: "Bad"
            case .note: "Note"
            }
        }

        var glyph: String {
            switch self {
            case .good: "checkmark"
            case .bad: "xmark"
            case .note: "info"
            }
        }
    }

    var meaning: Meaning? { Meaning.allCases.first { $0.ink == self } }

    /// Chip behind labels: contrasts with the ink.
    var backing: Color { self == .black || self == .blue || self == .green || self == .red ? .white : .black }
}

enum ReviewMarkupWeight: String, CaseIterable {
    case hairline, fine, regular, bold

    /// Diameter of the dot that stands for this size in the picker.
    var dot: CGFloat {
        switch self {
        case .hairline: 2
        case .fine: 4
        case .regular: 7
        case .bold: 11
        }
    }
}

/// Every stroke size in one row: one tap picks it, no menu to open.
struct ReviewWeightPicker: View {
    @Binding var selection: ReviewMarkupWeight
    var identifier = "reviewWeight"

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ReviewMarkupWeight.allCases, id: \.self) { size in
                let current = selection == size
                Button { selection = size } label: {
                    Circle()
                        .fill(Color.primary)
                        .frame(width: size.dot, height: size.dot)
                        .frame(width: 26, height: 28)
                        .background(current ? Color.accentColor.opacity(0.22) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(size.rawValue.capitalized)
                .accessibilityAddTraits(current ? .isSelected : [])
                .accessibilityIdentifier("\(identifier)-\(size.rawValue)")
                .help("Size: \(size.rawValue.capitalized)")
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Size")
        .fixedSize()
    }
}

/// The same renderer draws into the editor and into the exported PNG.
struct ReviewMarkupPicture: View {
    let image: CGImage
    var items: [ReviewMarkupItem] = []
    var draft: ReviewMarkupItem?
    var selected: UUID?
    /// The eraser's reach, shown as a ring while it is down.
    var eraser: (center: CGPoint, radius: CGFloat)?

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.high)
            .overlay { ReviewMarkupLayer(items: items, draft: draft, selected: selected, eraser: eraser) }
            .clipped()
    }
}

extension ReviewMarkupPicture {
    /// The picture with the marks drawn on it, at the picture's own size, as PNG data.
    @MainActor static func png(image: CGImage, items: [ReviewMarkupItem]) -> Data? {
        let renderer = ImageRenderer(content: ReviewMarkupPicture(image: image, items: items)
            .frame(width: CGFloat(image.width), height: CGFloat(image.height)))
        let bytes = NSMutableData()
        guard let rendered = renderer.cgImage,
              let png = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(png, rendered, nil)
        guard CGImageDestinationFinalize(png) else { return nil }
        return bytes as Data
    }
}

/// The marks alone, drawn over whatever is under them (a picture, a playing video), filling
/// the space they are given: positions are fractions of it.
struct ReviewMarkupLayer: View {
    var items: [ReviewMarkupItem] = []
    var draft: ReviewMarkupItem?
    var selected: UUID?
    var eraser: (center: CGPoint, radius: CGFloat)?

    var body: some View {
        Canvas { context, size in
            var pinNumber = 0
            for item in items {
                if item.kind == .pin { pinNumber += 1 }
                draw(item, number: pinNumber, in: context, size: size)
            }
            if let draft {
                draw(draft, number: items.filter { $0.kind == .pin }.count + 1, in: context, size: size)
            }
            if let selected, let item = items.first(where: { $0.id == selected }) {
                drawSelection(item, in: context, size: size)
            }
            if let eraser {
                // The radius is a fraction of the shorter side, as the eraser's hit test uses.
                let r = eraser.radius * min(size.width, size.height)
                let ring = CGRect(x: eraser.center.x * size.width - r, y: eraser.center.y * size.height - r,
                                  width: r * 2, height: r * 2)
                context.stroke(Path(ellipseIn: ring), with: .color(.white), lineWidth: max(1, r * 0.12))
                context.stroke(Path(ellipseIn: ring.insetBy(dx: r * 0.12, dy: r * 0.12)),
                               with: .color(.black.opacity(0.6)), lineWidth: max(0.5, r * 0.06))
            }
        }
        .allowsHitTesting(false)
    }

    private func draw(_ item: ReviewMarkupItem, number: Int, in context: GraphicsContext, size: CGSize) {
        let ink = ReviewMarkupColor(rawValue: item.color) ?? .red
        let shading = GraphicsContext.Shading.color(ink.color)
        let width = ReviewMarkupGeometry.lineWidth(item, in: size)
        func position(_ point: ReviewMarkupPoint) -> CGPoint {
            CGPoint(x: point.x * size.width, y: point.y * size.height)
        }
        let points = item.points.map(position)
        guard let first = points.first else { return }
        let path: Path
        switch item.kind {
        case .stroke:
            if points.count == 1 {
                context.fill(Path(ellipseIn: CGRect(x: first.x - width / 2, y: first.y - width / 2,
                                                    width: width, height: width)), with: shading)
                return
            }
            path = smoothPath(points)
        case .rectangle, .ellipse, .arrow, .line:
            guard points.count >= 2 else { return }
            path = shape(item.kind, from: first, to: points[1], width: width)
        case .text:
            let rect = ReviewMarkupGeometry.labelRect(item, in: size)
            let font = ReviewMarkupGeometry.fontSize(item, in: size)
            let padding = ReviewMarkupGeometry.labelPadding(fontSize: font)
            context.fill(Path(roundedRect: rect, cornerRadius: padding), with: .color(ink.backing.opacity(0.88)))
            context.stroke(Path(roundedRect: rect, cornerRadius: padding), with: shading, lineWidth: max(1, font * 0.07))
            let label = context.resolve(Text(item.text ?? "").font(.system(size: font, weight: .semibold))
                .foregroundColor(ink.color))
            context.draw(label, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
            return
        case .pin:
            let radius = ReviewMarkupGeometry.pinRadius(in: size)
            let rect = CGRect(x: first.x - radius, y: first.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: rect), with: shading)
            context.stroke(Path(ellipseIn: rect), with: .color(.white), lineWidth: max(1, radius * 0.18))
            let digits = context.resolve(Text("\(number)").font(.system(size: radius * 1.15, weight: .bold))
                .foregroundColor(ink == .white || ink == .yellow ? .black : .white))
            context.draw(digits, at: first, anchor: .center)
            return
        }
        context.stroke(path, with: shading, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    private func drawSelection(_ item: ReviewMarkupItem, in context: GraphicsContext, size: CGSize) {
        let dash = StrokeStyle(lineWidth: max(1, min(size.width, size.height) * 0.003), dash: [5, 4])
        if item.kind == .pin {
            guard let spot = item.points.first else { return }
            let r = ReviewMarkupGeometry.pinRadius(in: size) * 1.5
            let ring = Path(ellipseIn: CGRect(x: spot.x * size.width - r, y: spot.y * size.height - r,
                                              width: r * 2, height: r * 2))
            context.stroke(ring, with: .color(.accentColor), style: dash)
            return
        }
        let outline = ReviewMarkupGeometry.bounds(item, in: size).insetBy(dx: -3, dy: -3)
        context.stroke(Path(roundedRect: outline, cornerRadius: 4), with: .color(.accentColor), style: dash)
        let r = ReviewMarkupGeometry.handleRadius(in: size) * 0.6
        for center in ReviewMarkupGeometry.handles(item, in: size) {
            let handle = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            context.fill(handle, with: .color(.white))
            context.stroke(handle, with: .color(.accentColor), lineWidth: max(1, r * 0.25))
        }
    }

    /// Quadratic curves through the midpoints of the stored points.
    private func smoothPath(_ points: [CGPoint]) -> Path {
        Path { path in
            path.move(to: points[0])
            guard points.count > 2 else { path.addLine(to: points[1]); return }
            for index in 1..<(points.count - 1) {
                let mid = CGPoint(x: (points[index].x + points[index + 1].x) / 2,
                                  y: (points[index].y + points[index + 1].y) / 2)
                path.addQuadCurve(to: mid, control: points[index])
            }
            path.addLine(to: points[points.count - 1])
        }
    }

    private func shape(_ kind: ReviewMarkupItem.Kind, from: CGPoint, to: CGPoint, width: CGFloat) -> Path {
        let rect = CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y).standardized
        if kind == .rectangle { return Path(rect) }
        if kind == .ellipse { return Path(ellipseIn: rect) }
        return Path {
            $0.move(to: from)
            $0.addLine(to: to)
            if kind == .arrow {
                let angle = atan2(to.y - from.y, to.x - from.x)
                let length = min(width * 6, hypot(to.x - from.x, to.y - from.y) * 0.45)
                for side in [-CGFloat.pi / 6, CGFloat.pi / 6] {
                    $0.move(to: to)
                    $0.addLine(to: CGPoint(x: to.x - cos(angle + side) * length,
                                           y: to.y - sin(angle + side) * length))
                }
            }
        }
    }
}

/// Keep the source dimensions even when the displayed bitmap is decoded at a smaller size.
struct ReviewMarkupImage {
    let bitmap: CGImage
    let pixelSize: CGSize

    static func decode(_ data: Data) async -> Self? {
        await Task.detached(priority: .userInitiated) {
            guard let bitmap = TaskImage.downsampled(data, maxPixel: 3072) else { return nil }
            let source = CGImageSourceCreateWithData(data as CFData, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
            let width = properties?[kCGImagePropertyPixelWidth] as? CGFloat ?? CGFloat(bitmap.width)
            let height = properties?[kCGImagePropertyPixelHeight] as? CGFloat ?? CGFloat(bitmap.height)
            let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
            let size = (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            return Self(bitmap: bitmap, pixelSize: size)
        }.value
    }
}

struct ReviewImageZoom {
    enum Preset: Equatable {
        case fit, actual, custom(CGFloat)
    }

    var preset: Preset = .fit
    var fittedScale: CGFloat = 1
    var offset: CGSize = .zero

    var scale: CGFloat { scale(fitting: fittedScale) }
    var minimum: CGFloat { min(fittedScale, 1) }
    /// Up to 10 times the fitted size, and never less than 8 times the real pixels.
    var maximum: CGFloat { max(8, fittedScale * 10) }

    var title: String {
        if preset == .fit { return "Fit" }
        return "\(Int((scale * 100).rounded()))%"
    }

    func scale(fitting fit: CGFloat) -> CGFloat {
        switch preset {
        case .fit: fit
        case .actual: 1
        case .custom(let amount): amount
        }
    }

    mutating func toggleFit() {
        preset = preset == .fit ? .actual : .fit
        offset = .zero
    }

    mutating func setScale(_ value: CGFloat) {
        let next = max(minimum, min(maximum, value))
        let ratio = next / scale
        offset = CGSize(width: offset.width * ratio, height: offset.height * ratio)
        if abs(next - fittedScale) < 0.0001 {
            preset = .fit
            offset = .zero
        } else {
            preset = abs(next - 1) < 0.0001 ? .actual : .custom(next)
        }
    }
}

struct ReviewImageZoomControls: View {
    @Binding var zoom: ReviewImageZoom

    var body: some View {
        HStack(spacing: 2) {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { zoom.setScale(zoom.scale / 1.5) }
                .disabled(zoom.scale <= zoom.minimum)
                .accessibilityIdentifier("reviewZoomOut")
                .help("Zoom Out")
            Button(zoom.title) { zoom.toggleFit() }
                .font(.subheadline.monospacedDigit())
                .frame(minWidth: 42)
                .accessibilityLabel("Toggle Fit and 100%")
                .accessibilityValue(zoom.title)
                .accessibilityIdentifier("reviewZoomFit")
                .help(zoom.preset == .fit ? "View at 100%" : "Fit Image")
            Button("Zoom In", systemImage: "plus.magnifyingglass") { zoom.setScale(zoom.scale * 1.5) }
                .disabled(zoom.scale >= zoom.maximum)
                .accessibilityIdentifier("reviewZoomIn")
                .help("Zoom In")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.regular)
    }
}

/// A fitted image that can be magnified independently of its normalized annotation coordinates.
/// Where the pointer last asked for a context menu, and where the picture is drawn, so the menu's
/// actions can find the spot on the picture at the moment they run. Not state: it must not redraw.
final class ReviewPointerSpot {
    var viewport: CGPoint?
    var imageRect: CGRect = .zero

    /// The spot on the picture, 0...1 across and down, nil when the pointer was outside it.
    var normalized: CGPoint? {
        viewport.flatMap { ReviewMarkupGeometry.normalized($0, in: imageRect) }
    }
}

struct ReviewMarkupViewport: View {
    @Environment(\.displayScale) private var displayScale
    let image: ReviewMarkupImage
    @Binding var zoom: ReviewImageZoom
    var marks: [ReviewMarkupItem] = []
    var draft: ReviewMarkupItem?
    var selected: UUID?
    var eraser: (center: CGPoint, radius: CGFloat)?
    var panning = true
    var onDraw: ((CGPoint, CGPoint, Bool) -> Void)?
    var cancelDraw: (() -> Void)?
    /// A short two-finger (undo) or three-finger (redo) tap on a touch screen.
    var onMultiTap: ((ReviewTouchTap) -> Void)?

    var comparisonImage: ReviewMarkupImage?
    /// What the context menu calls the picture and the one compared to it.
    var imageNames: (image: String, comparison: String) = ("Image", "Comparison Image")
    var comparisonOpacity = 0.5
    var wipe: CGFloat?
    var handlesKeyboard = true
    var accessibilityTitle: String?
    /// A click or tap on the picture that did not move it.
    var onTap: (() -> Void)?
    /// Reports how large the picture is shown: points on screen per pixel of the image, so hit
    /// areas can keep the same size on screen at every zoom.
    var onScale: ((CGFloat) -> Void)?
    /// Floating controls for the selected mark, given its box and the viewport, both in the
    /// viewport's coordinates.
    var selectionControls: ((_ anchor: CGRect, _ viewport: CGSize) -> AnyView)?
    /// VoiceOver: select, edit or delete a mark.
    var onSelectMark: ((UUID) -> Void)?
    var onEditMark: ((UUID) -> Void)?
    var onDeleteMark: ((UUID) -> Void)?
    /// Actions for the spot under the pointer (comments, annotations), first in the context menu.
    var menuExtras: ((ReviewPointerSpot) -> AnyView)?
    /// More actions for the picture (link, verdicts), last in the context menu.
    var menuFooter: AnyView?

    @State private var pointer = ReviewPointerSpot()
    /// Bumped when a menu is asked for, so the menu is built for that spot.
    @State private var menuAsked = 0
    @State private var previousDrag: CGPoint?
    @State private var lastTap: (at: CGPoint, time: Date)?

    var body: some View {
        GeometryReader { geometry in
            let viewport = geometry.size
            let actual = CGSize(width: image.pixelSize.width / displayScale, height: image.pixelSize.height / displayScale)
            let fit = max(0.0001, min(viewport.width / actual.width, viewport.height / actual.height))
            let scale = zoom.scale(fitting: fit)
            let size = CGSize(width: actual.width * scale, height: actual.height * scale)
            let offset = bounded(zoom.offset, image: size, viewport: viewport)
            let center = CGPoint(x: viewport.width / 2 + offset.width, y: viewport.height / 2 + offset.height)
            let imageRect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                   width: size.width, height: size.height)
            let _ = { pointer.imageRect = imageRect }()
            ZStack {
                Rectangle().fill(.black.opacity(0.75))
                ReviewMarkupPicture(image: image.bitmap, items: marks, draft: draft, selected: selected, eraser: eraser)
                    .frame(width: size.width, height: size.height)
                    .background(.white)
                    .overlay {
                        if let comparisonImage {
                            Image(decorative: comparisonImage.bitmap, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .frame(width: size.width, height: size.height)
                                .opacity(comparisonOpacity)
                                .mask(alignment: .leading) {
                                    Rectangle().frame(width: size.width * (wipe ?? 1))
                                }
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityTitle ?? (panning ? "Pan the review image" : "Draw on the review image"))
                    .accessibilityIdentifier(accessibilityTitle == nil ? "reviewMarkupCanvas" : "reviewComparisonImage")
                    .position(center)
                    .allowsHitTesting(false)
                markElements(imageRect: imageRect)
                ReviewMarkupInput(
                    drag: { start, point, phase in
                        if phase == .cancel {
                            previousDrag = nil
                            cancelDraw?()
                        } else if panning {
                            if let previousDrag {
                                navigate(from: previousDrag, to: point, by: 1, actual: actual, fit: fit, viewport: viewport)
                            }
                            previousDrag = phase == .end ? nil : point
                            if phase == .end, hypot(point.x - start.x, point.y - start.y) < 6 {
                                if let lastTap, Date().timeIntervalSince(lastTap.time) < 0.35,
                                   hypot(point.x - lastTap.at.x, point.y - lastTap.at.y) < 30 {
                                    self.lastTap = nil
                                    doubleTap(at: point, actual: actual, fit: fit, viewport: viewport)
                                } else {
                                    lastTap = (point, Date())
                                    onTap?()
                                }
                            }
                        } else {
                            draw(from: start, to: point, within: imageRect, ended: phase == .end)
                        }
                    },
                    navigate: { anchor, destination, factor in
                        navigate(from: anchor, to: destination, by: factor, actual: actual, fit: fit, viewport: viewport)
                    },
                    zoomByKey: { zoom.setScale(zoom.scale * $0) },
                    handlesKeyboard: handlesKeyboard,
                    context: { pointer.viewport = $0; menuAsked += 1 },
                    multiTap: { onMultiTap?($0) }
                )
                .frame(width: viewport.width, height: viewport.height)
                .accessibilityHidden(true)
                if let selectionControls, let selected, let mark = marks.first(where: { $0.id == selected }) {
                    let pixels = image.pixelSize
                    let box = ReviewMarkupGeometry.bounds(mark, in: pixels)
                    let anchor = CGRect(x: imageRect.minX + box.minX * size.width / pixels.width,
                                        y: imageRect.minY + box.minY * size.height / pixels.height,
                                        width: box.width * size.width / pixels.width,
                                        height: box.height * size.height / pixels.height)
                    selectionControls(anchor, viewport)
                }
            }
            .frame(width: viewport.width, height: viewport.height)
            .contentShape(Rectangle())
            .clipped()
            .onChange(of: size.width / max(1, image.pixelSize.width), initial: true) { _, value in
                onScale?(value)
            }
            .onChange(of: fit, initial: true) {
                if handlesKeyboard { zoom.fittedScale = fit }
            }
        }
        .contextMenu { pictureMenu }
    }

    /// Right-click (Mac) or long-press (iPhone, iPad) on the picture: copy what is shown. Where a
    /// finger draws on the picture, a long press belongs to the drawing, unless the canvas has annotation actions to offer.
    @ViewBuilder private var pictureMenu: some View {
        #if os(iOS)
        if onDraw == nil || menuExtras != nil { menuItems }
        #else
        menuItems
        #endif
    }

    @ViewBuilder private var menuItems: some View {
        let _ = menuAsked
        if let menuExtras {
            menuExtras(pointer)
            Divider()
        }
        Button("Zoom to Fit", systemImage: "arrow.up.left.and.arrow.down.right") { zoom.preset = .fit; zoom.offset = .zero }
            .disabled(zoom.preset == .fit)
        Button("Actual Size", systemImage: "1.magnifyingglass") { zoom.preset = .actual; zoom.offset = .zero }
            .disabled(zoom.preset == .actual)
        Divider()
        if let comparisonImage {
            ReviewImageMenu(image: image.bitmap, title: "Copy \(imageNames.image)", name: imageNames.image)
            ReviewImageMenu(image: comparisonImage.bitmap, title: "Copy \(imageNames.comparison)", name: imageNames.comparison)
        } else {
            ReviewImageMenu(image: image.bitmap, name: accessibilityTitle ?? "Review image")
        }
        if let menuFooter {
            Divider()
            menuFooter
        }
    }

    /// Every mark as a VoiceOver element, with Edit and Delete actions.
    private func markElements(imageRect: CGRect) -> some View {
        ZStack {
            ForEach(Array(marks.enumerated()), id: \.element.id) { _, mark in
                let pixels = image.pixelSize
                let box = ReviewMarkupGeometry.bounds(mark, in: pixels)
                let width = max(24, box.width * imageRect.width / pixels.width)
                let height = max(24, box.height * imageRect.height / pixels.height)
                Color.clear
                    .frame(width: width, height: height)
                    .position(x: imageRect.minX + box.midX * imageRect.width / pixels.width,
                              y: imageRect.minY + box.midY * imageRect.height / pixels.height)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(markDescription(mark))
                    .accessibilityAddTraits(selected == mark.id ? [.isButton, .isSelected] : .isButton)
                    .accessibilityHint("Select this mark")
                    .accessibilityAction { onSelectMark?(mark.id) }
                    .accessibilityAction(named: "Edit") { onEditMark?(mark.id) }
                    .accessibilityAction(named: "Delete") { onDeleteMark?(mark.id) }
                    .allowsHitTesting(false)
            }
        }
    }

    private func markDescription(_ mark: ReviewMarkupItem) -> String {
        let ink = mark.color.capitalized
        switch mark.kind {
        case .pin:
            let number = (marks.filter { $0.kind == .pin }.firstIndex { $0.id == mark.id } ?? 0) + 1
            let note = (mark.text ?? "").isEmpty ? "no note" : mark.text ?? ""
            return "Pin \(number), \(ink): \(note)"
        case .text: return "Label, \(ink): \(mark.text ?? "")"
        case .stroke: return "Freehand stroke, \(ink)"
        case .line: return "Line, \(ink)"
        case .arrow: return "Arrow, \(ink)"
        case .rectangle: return "Rectangle, \(ink)"
        case .ellipse: return "Ellipse, \(ink)"
        }
    }

    /// Double tap: from the fitted picture zoom in on the spot, from any zoom back to the fit.
    private func doubleTap(at point: CGPoint, actual: CGSize, fit: CGFloat, viewport: CGSize) {
        let scale = zoom.scale(fitting: fit)
        if zoom.preset == .fit {
            let target = min(zoom.maximum, max(fit * 3, 1))
            navigate(from: point, to: point, by: target / scale, actual: actual, fit: fit, viewport: viewport)
        } else {
            zoom.preset = .fit
            zoom.offset = .zero
        }
    }

    private func draw(from start: CGPoint, to point: CGPoint, within rect: CGRect, ended: Bool) {
        guard rect.width > 0, rect.height > 0, rect.contains(start) else { return }
        func normalized(_ point: CGPoint) -> CGPoint {
            CGPoint(x: max(0, min(1, (point.x - rect.minX) / rect.width)),
                    y: max(0, min(1, (point.y - rect.minY) / rect.height)))
        }
        onDraw?(normalized(start), normalized(point), ended)
    }

    private func navigate(from anchor: CGPoint, to destination: CGPoint, by factor: CGFloat,
                          actual: CGSize, fit: CGFloat, viewport: CGSize) {
        let scale = zoom.scale(fitting: fit)
        var next = zoom
        if factor != 1 { next.setScale(scale * factor) }
        let nextScale = next.scale(fitting: fit)
        let ratio = nextScale / scale
        let center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        let original = CGSize(width: actual.width * scale, height: actual.height * scale)
        let offset = bounded(zoom.offset, image: original, viewport: viewport)
        let proposed = CGSize(width: destination.x - center.x + (center.x + offset.width - anchor.x) * ratio,
                              height: destination.y - center.y + (center.y + offset.height - anchor.y) * ratio)
        let size = CGSize(width: actual.width * nextScale, height: actual.height * nextScale)
        next.offset = bounded(proposed, image: size, viewport: viewport)
        zoom = next
    }

    private func bounded(_ offset: CGSize, image: CGSize, viewport: CGSize) -> CGSize {
        let x = max(0, (image.width - viewport.width) / 2)
        let y = max(0, (image.height - viewport.height) / 2)
        return CGSize(width: max(-x, min(x, offset.width)), height: max(-y, min(y, offset.height)))
    }
}

/// Places its one child next to a box: below it when that fits, else above, kept inside the bounds.
struct ReviewSelectionPlacement: Layout {
    var anchor: CGRect
    var margin: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let room = CGSize(width: max(0, bounds.width - 16), height: bounds.height)
        let size = child.sizeThatFits(ProposedViewSize(width: room.width, height: nil))
        var x = anchor.midX - size.width / 2
        x = max(bounds.minX + 8, min(bounds.maxX - size.width - 8, x))
        var y = anchor.maxY + margin
        if y + size.height > bounds.maxY - 8 { y = anchor.minY - margin - size.height }
        y = max(bounds.minY + 8, min(bounds.maxY - size.height - 8, y))
        child.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(size))
    }
}

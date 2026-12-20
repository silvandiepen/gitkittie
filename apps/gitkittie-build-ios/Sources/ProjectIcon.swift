import SwiftUI
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PhotosUI

struct ProjectIconDesign: Codable {
    struct Shape: Codable {
        let kind: String
        let color: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        let radius: Double
        let angle: Double
    }

    let background: String
    let shapes: [Shape]

    static let schema = """
        {"type":"object","properties":{"background":{"type":"string"},
        "shapes":{"type":"array","items":{"type":"object","properties":{
        "kind":{"type":"string","enum":["rectangle","ellipse","triangle","line"]},
        "color":{"type":"string"},"x":{"type":"number"},"y":{"type":"number"},
        "width":{"type":"number"},"height":{"type":"number"},"radius":{"type":"number"},
        "angle":{"type":"number"}},"required":["kind","color","x","y","width","height","radius","angle"],
        "additionalProperties":false}}},"required":["background","shapes"],"additionalProperties":false}
        """
}

enum ProjectIcon {
    static let relativePath = "Assets.xcassets/AppIcon.appiconset/AppIcon.png"
    static let catalogPath = "Assets.xcassets/AppIcon.appiconset/Contents.json"
    static let catalog = Data("""
        {"images":[{"filename":"AppIcon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],
        "info":{"author":"xcode","version":1}}
        """.utf8)

    enum Issue: LocalizedError {
        case invalidImage, invalidDesign(String)
        var errorDescription: String? {
            switch self {
            case .invalidImage: "Choose an image that can be converted to an opaque square PNG."
            case .invalidDesign(let reason): "Invalid icon design: \(reason)"
            }
        }
    }

    static func normalize(_ data: Data, fit: Bool = false, size: Int = 1024) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 4096
              ] as CFDictionary),
              let context = makeContext(size) else { throw Issue.invalidImage }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let scale = fit ? min(Double(size) / Double(image.width), Double(size) / Double(image.height))
                        : max(Double(size) / Double(image.width), Double(size) / Double(image.height))
        let width = Double(image.width) * scale
        let height = Double(image.height) * scale
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (Double(size) - width) / 2, y: (Double(size) - height) / 2,
                                     width: width, height: height))
        return try png(context)
    }

    static func render(_ design: ProjectIconDesign) throws -> Data {
        guard let background = color(design.background) else { throw Issue.invalidDesign("background must be a six-digit hex color") }
        guard (1...40).contains(design.shapes.count) else { throw Issue.invalidDesign("use between 1 and 40 shapes") }
        guard let context = makeContext(1024) else { throw Issue.invalidImage }
        context.setFillColor(background)
        context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
        context.translateBy(x: 0, y: 1024)
        context.scaleBy(x: 10.24, y: -10.24)
        for (index, shape) in design.shapes.enumerated() {
            let numbers = [shape.x, shape.y, shape.width, shape.height, shape.radius, shape.angle]
            let hasArea = shape.width > 0 && shape.height > 0
            let isLine = shape.kind == "line" && (shape.width > 0 || shape.height > 0)
            guard numbers.allSatisfy(\.isFinite), hasArea || isLine,
                  (0...100).contains(shape.x), (0...100).contains(shape.y),
                  (0...100).contains(shape.width), (0...100).contains(shape.height),
                  (0...50).contains(shape.radius), abs(shape.angle) <= 360,
                  let ink = color(shape.color) else { throw Issue.invalidDesign("shape \(index + 1) has an invalid color or geometry") }
            let rect = CGRect(x: -shape.width / 2, y: -shape.height / 2, width: shape.width, height: shape.height)
            context.saveGState()
            context.translateBy(x: shape.x + shape.width / 2, y: shape.y + shape.height / 2)
            context.rotate(by: shape.angle * .pi / 180)
            context.setFillColor(ink)
            context.setStrokeColor(ink)
            switch shape.kind {
            case "rectangle":
                let radius = min(shape.radius, shape.width / 2, shape.height / 2)
                context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.fillPath()
            case "ellipse": context.fillEllipse(in: rect)
            case "triangle":
                context.move(to: CGPoint(x: 0, y: rect.minY))
                context.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                context.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                context.closePath()
                context.fillPath()
            case "line":
                context.setLineCap(.round)
                context.setLineWidth(max(1, shape.radius))
                context.move(to: CGPoint(x: rect.minX, y: rect.minY))
                context.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                context.strokePath()
            default:
                context.restoreGState()
                throw Issue.invalidDesign("shape \(index + 1) has an unknown kind")
            }
            context.restoreGState()
        }
        return try png(context)
    }

    static func defaultPNG() throws -> Data {
        try render(ProjectIconDesign(background: "16334D", shapes: [
            .init(kind: "rectangle", color: "80D6AB", x: 24, y: 24, width: 52, height: 52, radius: 15, angle: 0),
            .init(kind: "rectangle", color: "16334D", x: 38, y: 38, width: 24, height: 24, radius: 7, angle: 0)
        ]))
    }

    static func save(_ data: Data, in project: URL) throws {
        let icon = project.appending(path: relativePath)
        try FileManager.default.createDirectory(at: icon.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: icon, options: .atomic)
        try catalog.write(to: project.appending(path: catalogPath), options: .atomic)
    }

    private static func color(_ string: String) -> CGColor? {
        let hex = string.hasPrefix("#") ? String(string.dropFirst()) : string
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return CGColor(red: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    private static func makeContext(_ size: Int) -> CGContext? {
        CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    private static func png(_ context: CGContext) throws -> Data {
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Issue.invalidImage
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Issue.invalidImage }
        return data as Data
    }
}

struct ProjectIconEditor: View {
    @Binding var icon: Data?
    let busy: Bool
    let signedIn: Bool
    let generate: (String, @escaping (Data?) -> Void) -> Void
    @State private var direction = ""
    @State private var photo: PhotosPickerItem?
    @State private var source: Data?
    @State private var fit = false
    @State private var importsFile = false
    @State private var error: String?

    var body: some View {
        Section {
            if let icon, let image = UIImage(data: icon) {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: 180).clipShape(RoundedRectangle(cornerRadius: 38))
                    .frame(maxWidth: .infinity).accessibilityLabel("App icon preview")
            }
            TextField("Describe the icon you want", text: $direction, axis: .vertical)
            Button("Generate Icon with Codex", systemImage: "sparkles") {
                error = nil
                generate(direction) { result in
                    if let result { icon = result; source = nil }
                    else { error = "Codex could not generate an icon. Try a different description." }
                }
            }
            .disabled(busy || !signedIn)
            if busy { ProgressView("Designing icon…") }
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Choose from Photos", systemImage: "photo.on.rectangle")
            }.disabled(busy)
            Button("Import Image from Files", systemImage: "folder") { importsFile = true }.disabled(busy)
            if source != nil {
                Toggle("Fit entire image", isOn: $fit)
            }
            Button("Use Default Icon", systemImage: "app") {
                source = nil
                do { icon = try ProjectIcon.defaultPNG(); error = nil }
                catch { self.error = error.localizedDescription }
            }.disabled(busy)
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        } header: {
            Text("App Icon")
        } footer: {
            Text("Images are converted to a 1024 × 1024 opaque PNG. The preview shows the Home Screen crop.")
        }
        .onChange(of: photo) { _, selected in
            guard let selected else { return }
            Task {
                do {
                    if let data = try await selected.loadTransferable(type: Data.self) { importImage(data) }
                } catch { self.error = error.localizedDescription }
            }
        }
        .onChange(of: fit) {
            if let source { importImage(source) }
        }
        .fileImporter(isPresented: $importsFile, allowedContentTypes: [.image]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                importImage(try Data(contentsOf: url))
            } catch { self.error = error.localizedDescription }
        }
    }

    private func importImage(_ data: Data) {
        do {
            icon = try ProjectIcon.normalize(data, fit: fit)
            source = data
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

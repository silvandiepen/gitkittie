import GitKanbanKit
import GitKittieKit
import ImageIO
import SwiftUI
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

// Pictures in a review request: the files under review and the pictures in its notes.
// Shared by the Mac and iPhone apps. A long request holds dozens of large screenshots;
// each is decoded off the main thread at the size it is shown, once, and kept, so
// scrolling neither stalls on a decode nor loads a picture again when it comes back.

enum ReviewImageDecoder {
    /// Decodes a picture no larger than `maxPixel` on its longest side, away from the main
    /// thread. A full-size decode of every image in a request is what stalls scrolling and,
    /// on iPhone, runs the app out of memory.
    static func image(from data: Data, maxPixel: Int) async -> PlatformImage? {
        let cgImage = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        guard let cgImage else { return nil }
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        return UIImage(cgImage: cgImage)
        #endif
    }
}

/// Decoded review pictures, by request, file and size. Pictures of a request never change
/// under the same name (a redo is a new file), so a decoded one is good until memory is short.
@MainActor
enum ReviewImageCache {
    private static let cache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        // About 60 screen-sized pictures.
        cache.totalCostLimit = 300 * 1024 * 1024
        return cache
    }()

    private static func key(_ request: ReviewRequest, _ file: String, _ maxPixel: Int) -> NSString {
        "\(request.ref.id)/\(file)@\(maxPixel)" as NSString
    }

    /// The picture if it is decoded already: drawn at once, without a placeholder in between.
    static func cached(_ request: ReviewRequest, file: String, maxPixel: Int) -> PlatformImage? {
        cache.object(forKey: key(request, file, maxPixel))
    }

    static func load(_ model: AppModel, _ request: ReviewRequest, file: String, maxPixel: Int) async -> PlatformImage? {
        if let hit = cached(request, file: file, maxPixel: maxPixel) { return hit }
        guard let data = await model.assetData(request, file: file),
              let image = await ReviewImageDecoder.image(from: data, maxPixel: maxPixel) else { return nil }
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        let pixels = Int(image.size.width * image.size.height)
        #else
        let pixels = Int(image.size.width * image.size.height * image.scale * image.scale)
        #endif
        cache.setObject(image, forKey: key(request, file, maxPixel), cost: pixels * 4)
        return image
    }
}

extension Image {
    init(platformImage: PlatformImage) {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

/// A picture of a review request, loaded through the board's source (folders, the folder
/// server and provider repositories alike), decoded at the size it is shown.
struct ReviewImage: View {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    let file: String
    /// The longest side to decode to, in pixels.
    var maxPixel = 1600
    @State private var image: PlatformImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let shown = image ?? ReviewImageCache.cached(request, file: file, maxPixel: maxPixel) {
                Image(platformImage: shown).resizable().scaledToFit()
            } else if failed {
                // Say which file: a request that points outside its folder (`../../art/…`)
                // otherwise shows a wall of identical broken pictures.
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark").font(.system(size: 32)).foregroundStyle(.tertiary)
                    Text("Can't load \(file)").font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).lineLimit(3).truncationMode(.middle)
                        .padding(.horizontal, 10)
                }
                .accessibilityElement(children: .combine)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(request.ref.id)/\(file)@\(maxPixel)") {
            guard image == nil else { return }
            if let loaded = await ReviewImageCache.load(model, request, file: file, maxPixel: maxPixel) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

/// Putting the picture being looked at on the pasteboard, or in a file, for the context menus of
/// the viewers.
enum ReviewImagePasteboard {
    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    @discardableResult
    static func copy(_ image: CGImage) -> Bool {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var wrote = false
        if let png = pngData(image) { wrote = pasteboard.setData(png, forType: .png) }
        let picture = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        if let tiff = picture.tiffRepresentation { wrote = pasteboard.setData(tiff, forType: .tiff) || wrote }
        return wrote
        #else
        UIPasteboard.general.image = UIImage(cgImage: image)
        return true
        #endif
    }

    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    /// Asks where to put the picture, then writes it as a PNG.
    @MainActor static func save(_ image: CGImage, suggestedName: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = suggestedName.hasSuffix(".png") ? suggestedName : suggestedName + ".png"
        guard panel.runModal() == .OK, let url = panel.url, let png = pngData(image) else { return }
        try? png.write(to: url)
    }
    #endif
}

/// "Copy Image" (and Share / Save on the platforms that have them) for a picture in a viewer.
struct ReviewImageMenu: View {
    let image: CGImage
    var title = "Copy Image"
    var name = "Review image"

    var body: some View {
        Button(title, systemImage: "doc.on.doc") { ReviewImagePasteboard.copy(image) }
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        Button("Save Image…", systemImage: "square.and.arrow.down") { ReviewImagePasteboard.save(image, suggestedName: name) }
        #else
        ShareLink(item: Image(decorative: image, scale: 1), preview: SharePreview(name, image: Image(decorative: image, scale: 1))) {
            Label("Share…", systemImage: "square.and.arrow.up")
        }
        #endif
    }
}

/// Copy Link to File and Open in Browser for one file of a request, in the viewers' context menus.
/// The link is found when the item is chosen: a file in the bucket links to the bucket.
struct ReviewFileLinkButtons: View {
    @Environment(AppModel.self) private var model
    #if !(canImport(AppKit) && !targetEnvironment(macCatalyst))
    @Environment(\.openURL) private var openURL
    #endif
    let request: ReviewRequest
    let file: String

    var body: some View {
        Button("Copy Link to File", systemImage: "link") {
            Task {
                guard let link = await model.reviewFileLink(request, file: file) else { return missing() }
                let text = link.isFileURL ? link.path : link.absoluteString
                #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                #else
                if link.isFileURL { UIPasteboard.general.string = text } else { UIPasteboard.general.url = link }
                #endif
            }
        }
        Button("Open in Browser", systemImage: "safari") {
            Task {
                guard let link = await model.reviewFileLink(request, file: file) else { return missing() }
                #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                if link.isFileURL { NSWorkspace.shared.activateFileViewerSelecting([link]) } else { NSWorkspace.shared.open(link) }
                #else
                openURL(link)
                #endif
            }
        }
    }

    private func missing() {
        model.errorMessage = "This file has no web link: it is in storage without a public address."
    }
}

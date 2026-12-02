import Foundation
import ImageIO
import UniformTypeIdentifiers
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// What `MediaEncoder` decided to keep.
public struct EncodedMedia: Equatable, Sendable {
    public var data: Data
    public var mimeType: String
    /// Lowercase, no dot.
    public var fileExtension: String
    /// The file name to use: the input name, with its extension changed when the type changed.
    public var name: String
    public var changed: Bool
}

/// Shrinks pictures before they are stored, and leaves everything else alone. Pure: bytes in,
/// bytes out, nothing written anywhere.
///
/// - Opaque raster pictures (PNG, JPEG, HEIC, TIFF, WebP, BMP) become JPEG, quality 0.82, longest
///   side at most 2560 px.
/// - Pictures with real transparency become PNG, same size cap.
/// - Animated GIFs, SVG, PDF, multi-frame images and anything that is not a picture are never touched.
/// - The original bytes are kept when the result is not at least 10% smaller, and whenever the
///   caller asks for `keepOriginal`.
public enum MediaEncoder {
    public static let maxLongestSide = 2560
    public static let jpegQuality = 0.82

    static let compressible: Set<String> = [
        "public.png", "public.jpeg", "public.heic", "public.heif", "public.tiff", "org.webmproject.webp",
        "com.microsoft.bmp"
    ]

    /// The picture type identifier ImageIO sees in these bytes (any image, GIF included), else nil.
    public static func pictureType(of data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source) as String?,
              UTType(type)?.conforms(to: .image) == true else { return nil }
        return type
    }

    public static func encode(_ data: Data, name: String, keepOriginal: Bool = false) -> EncodedMedia {
        let type = pictureType(of: data)
        let original = EncodedMedia(
            data: data, mimeType: mimeType(for: type, name: name), fileExtension: fileExtension(of: name, type: type),
            name: name, changed: false)
        guard !keepOriginal, let type, compressible.contains(type),
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return original }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxLongestSide, max(width, height))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let pixels = rgba(image) else { return original }
        let transparent = hasTransparency(pixels)
        let outType: UTType = transparent ? .png : .jpeg
        guard let encoded = encodeImage(transparent ? pixels.image : opaque(pixels) ?? pixels.image,
                                        as: outType, quality: jpegQuality),
              encoded.count * 10 <= data.count * 9 else { return original }
        let ext = transparent ? "png" : "jpg"
        return EncodedMedia(
            data: encoded, mimeType: outType.preferredMIMEType ?? "application/octet-stream", fileExtension: ext,
            name: replacingExtension(of: name, with: ext, unlessOneOf: transparent ? ["png"] : ["jpg", "jpeg"]),
            changed: true)
    }

    // MARK: Pixels

    private struct Pixels { let image: CGImage; let bytes: [UInt8]; let width: Int; let height: Int }

    private static func rgba(_ image: CGImage) -> Pixels? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> CGImage? in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()
        }
        guard let drawn else { return nil }
        return Pixels(image: drawn, bytes: bytes, width: width, height: height)
    }

    private static func hasTransparency(_ pixels: Pixels) -> Bool {
        var index = 3
        while index < pixels.bytes.count {
            if pixels.bytes[index] != 255 { return true }
            index += 4
        }
        return false
    }

    /// The same pixels without an alpha channel (JPEG has none).
    private static func opaque(_ pixels: Pixels) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(pixels.image, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        return context.makeImage()
    }

    private static func encodeImage(_ image: CGImage, as type: UTType, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            return nil
        }
        var options: [CFString: Any] = [:]
        if type == .jpeg { options[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    // MARK: Names and types

    static func mimeType(for pictureType: String?, name: String) -> String {
        if let pictureType, let mime = UTType(pictureType)?.preferredMIMEType { return mime }
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "bin" { return "application/octet-stream" } // UTType maps .bin to MacBinary
        return (ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType) ?? "application/octet-stream"
    }

    static func fileExtension(of name: String, type: String?) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        return type.flatMap { UTType($0)?.preferredFilenameExtension } ?? ""
    }

    static func replacingExtension(of name: String, with ext: String, unlessOneOf same: [String]) -> String {
        let current = (name as NSString).pathExtension
        if same.contains(current.lowercased()) { return name }
        let stem = current.isEmpty ? name : (name as NSString).deletingPathExtension
        return stem.isEmpty ? "picture.\(ext)" : "\(stem).\(ext)"
    }
}

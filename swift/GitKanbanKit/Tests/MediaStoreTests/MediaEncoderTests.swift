import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import GitKanbanKit

final class MediaEncoderTests: XCTestCase {
    /// A noisy picture (so PNG is large and JPEG much smaller), optionally with a transparent corner.
    private func picture(width: Int, height: Int, type: UTType = .png, transparent: Bool = false, noisy: Bool = true, noiseMask: UInt8 = 0x1F) -> Data {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var seed: UInt32 = 12345
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if noisy {
                    seed = seed &* 1664525 &+ 1013904223
                    let v = UInt8(truncatingIfNeeded: seed >> 24)
                    bytes[i] = UInt8((x * 255) / max(width, 1)) &+ (v & noiseMask)
                    bytes[i + 1] = UInt8((y * 255) / max(height, 1)) &+ (v & noiseMask)
                    bytes[i + 2] = v & noiseMask
                } else { bytes[i] = 200; bytes[i + 1] = 30; bytes[i + 2] = 30 }
                bytes[i + 3] = (transparent && x < width / 2) ? 0 : 255
                if transparent && x < width / 2 { bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 0 }
            }
        }
        let context = bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        }
        let image = context.makeImage()!
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private func size(of data: Data) -> (Int, Int) {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
        return ((p[kCGImagePropertyPixelWidth] as! NSNumber).intValue, (p[kCGImagePropertyPixelHeight] as! NSNumber).intValue)
    }

    func testLargeOpaquePngBecomesSmallerJpeg() {
        let input = picture(width: 3200, height: 1600)
        let out = MediaEncoder.encode(input, name: "Photo.PNG")
        XCTAssertTrue(out.changed)
        XCTAssertEqual(out.mimeType, "image/jpeg")
        XCTAssertEqual(out.fileExtension, "jpg")
        XCTAssertEqual(out.name, "Photo.jpg")
        XCTAssertLessThan(out.data.count * 10, input.count * 9)
        let (w, h) = size(of: out.data)
        XCTAssertEqual(max(w, h), 2560)
        XCTAssertEqual(w, 2560); XCTAssertEqual(h, 1280)
    }

    func testTransparentPictureStaysPngAndIsCapped() {
        let input = picture(width: 3000, height: 3000, transparent: true, noiseMask: 0x03)
        let out = MediaEncoder.encode(input, name: "logo.png")
        XCTAssertTrue(out.changed)
        XCTAssertEqual(out.mimeType, "image/png")
        XCTAssertEqual(out.name, "logo.png")
        XCTAssertEqual(size(of: out.data).0, 2560)
        XCTAssertEqual(MediaEncoder.pictureType(of: out.data), "public.png")
    }

    func testAlreadySmallPictureIsKept() {
        let input = picture(width: 64, height: 64, noisy: false)
        let out = MediaEncoder.encode(input, name: "tiny.png")
        XCTAssertFalse(out.changed)
        XCTAssertEqual(out.data, input)
        XCTAssertEqual(out.mimeType, "image/png")
        XCTAssertEqual(out.name, "tiny.png")
    }

    func testKeepOriginalIsHonoured() {
        let input = picture(width: 3200, height: 1600)
        let out = MediaEncoder.encode(input, name: "a.png", keepOriginal: true)
        XCTAssertEqual(out.data, input)
        XCTAssertFalse(out.changed)
    }

    func testTiffAndBmpAreCompressed() {
        for (type, name) in [(UTType.tiff, "a.tiff"), (UTType.bmp, "a.bmp")] {
            let out = MediaEncoder.encode(picture(width: 1200, height: 900, type: type), name: name)
            XCTAssertTrue(out.changed, name)
            XCTAssertEqual(out.mimeType, "image/jpeg")
            XCTAssertEqual(out.name, "a.jpg")
        }
    }

    func testJpegIsOnlyReplacedWhenClearlySmaller() {
        let big = picture(width: 3200, height: 2400, type: .jpeg)
        let out = MediaEncoder.encode(big, name: "p.jpeg")
        XCTAssertEqual(size(of: out.data).0, 2560, "downscaling makes it much smaller")
        XCTAssertEqual(out.name, "p.jpeg", "extension kept when the type did not change")
        let small = picture(width: 400, height: 300, type: .jpeg)
        XCTAssertEqual(MediaEncoder.encode(small, name: "s.jpg").data, small, "a re-encode is not 10% smaller")
    }

    func testNonPicturesAreUntouched() {
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)
        let pdf = Data("%PDF-1.4\n%%EOF\n".utf8)
        let text = Data("hello".utf8)
        for (data, name, mime) in [(svg, "a.svg", "image/svg+xml"), (pdf, "a.pdf", "application/pdf"), (text, "a.txt", "text/plain")] {
            let out = MediaEncoder.encode(data, name: name)
            XCTAssertEqual(out.data, data, name)
            XCTAssertFalse(out.changed)
            XCTAssertEqual(out.mimeType, mime, name)
            XCTAssertEqual(out.name, name)
        }
    }

    func testGifIsNeverTouched() {
        let gif = picture(width: 2000, height: 2000, type: .gif)
        let out = MediaEncoder.encode(gif, name: "anim.gif")
        XCTAssertEqual(out.data, gif)
        XCTAssertEqual(out.mimeType, "image/gif")
    }

    func testPictureTypeDetection() {
        XCTAssertEqual(MediaEncoder.pictureType(of: picture(width: 8, height: 8)), "public.png")
        XCTAssertNil(MediaEncoder.pictureType(of: Data("hello".utf8)))
        XCTAssertNil(MediaEncoder.pictureType(of: Data()))
    }
}

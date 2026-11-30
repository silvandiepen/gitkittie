import CoreTransferable
import Foundation
import ImageIO
import UniformTypeIdentifiers

private struct TerminalImageError: LocalizedError {
    let message: String

    init(_ message: String) { self.message = message }

    var errorDescription: String? { message }
}

struct TerminalImage: Transferable, Sendable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in
            TerminalImage(data: data)
        }
        FileRepresentation(importedContentType: .image) { file in
            try TerminalImage.read(file.file)
        }
    }

    static func read(_ url: URL) throws -> TerminalImage {
        let properties = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard properties.isRegularFile == true, let size = properties.fileSize, size <= 32 * 1024 * 1024 else {
            throw TerminalImageError("Choose an image file smaller than 32 MB.")
        }
        return TerminalImage(data: try Data(contentsOf: url))
    }

    func encoded() throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else {
            throw TerminalImageError("This image couldn’t be opened.")
        }
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else {
            throw TerminalImageError("This image couldn’t be prepared.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), result.length <= 8 * 1024 * 1024 else {
            throw TerminalImageError("Choose an image that fits within 8 MB.")
        }
        return result as Data
    }
}

import Foundation
import ImageIO
import UniformTypeIdentifiers
import ZIPFoundation

struct StoreListingDraft: Codable, Equatable {
    var subtitle = ""
    var keywords = ""
    var description = ""
    var privacyPolicyURL = ""
    var privacyNotes = ""
    var reviewNotes = ""
    var storeName: String? = nil
    var supportURL: String? = nil
    var locale: String? = nil

    var listingLocale: String {
        let allowed = ["en-US", "en-GB", "nl-NL", "de-DE", "fr-FR", "es-ES", "it-IT", "pt-PT", "pt-BR"]
        return locale.flatMap { allowed.contains($0) ? $0 : nil } ?? "en-US"
    }
}

struct StoreReleasePackage: Sendable {
    let projectID: UUID
    let title: String

    private var directory: URL {
        get throws {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let directory = support.appending(path: "Workspaces/\(projectID.uuidString)/GitKittieBuild/Release",
                                              directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
    }

    var draft: StoreListingDraft {
        get throws {
            let file = try directory.appending(path: "Listing.json")
            guard FileManager.default.fileExists(atPath: file.path) else { return StoreListingDraft() }
            return try JSONDecoder().decode(StoreListingDraft.self, from: Data(contentsOf: file))
        }
    }

    private var starterDirectory: URL {
        get throws { try directory.deletingLastPathComponent().appending(path: "SwiftUIStarter", directoryHint: .isDirectory) }
    }

    private var iconURL: URL? {
        guard let starter = try? starterDirectory, let release = try? directory else { return nil }
        let canonical = starter.appending(path: ProjectIcon.relativePath)
        let legacy = release.appending(path: "AppIcon.png")
        return [canonical, legacy].first { FileManager.default.fileExists(atPath: $0.path) }
    }

    var iconExists: Bool { iconURL != nil }
    var iconData: Data? { iconURL.flatMap { try? Data(contentsOf: $0) } }

    func save(_ draft: StoreListingDraft) throws {
        let file = try directory.appending(path: "Listing.json")
        try JSONEncoder().encode(draft).write(to: file, options: .atomic)
    }

    func screenshots() throws -> [URL] {
        let folder = try directory.appending(path: "Screenshots", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles]).sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }
    }

    func importIcon(_ file: URL) throws {
        let scope = file.startAccessingSecurityScopedResource()
        defer { if scope { file.stopAccessingSecurityScopedResource() } }
        try ProjectIcon.save(ProjectIcon.normalize(Data(contentsOf: file)), in: starterDirectory)
    }

    func importScreenshots(_ files: [URL]) throws {
        try saveScreenshots(files.map(validate))
    }

    func importScreenshotData(_ data: [Data]) throws {
        try saveScreenshots(data.map(validate))
    }

    private func saveScreenshots(_ images: [StoreImage]) throws {
        let folder = try directory.appending(path: "Screenshots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let batch = UUID().uuidString.lowercased()
        var written: [URL] = []
        do {
            for (index, image) in images.enumerated() {
                let name = "Screenshot-\(batch)-\(index + 1)" + (image.type == .png ? ".png" : ".jpg")
                let file = folder.appending(path: name)
                try image.data.write(to: file, options: .atomic)
                written.append(file)
            }
        } catch {
            for file in written { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    func removeScreenshot(_ screenshot: URL) throws {
        guard try screenshots().contains(screenshot) else { return }
        try FileManager.default.removeItem(at: screenshot)
    }

    func export() throws -> URL {
        let files = FileManager.default
        let draft = try draft
        let screenshots = try screenshots()
        guard let iconURL, !screenshots.isEmpty else { throw Issue.missingMedia }

        let staging = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let package = staging.appending(path: "App Store Review", directoryHint: .isDirectory)
        let archive = staging.appending(path: "GitKittie App Store Review.zip")
        do {
            try files.createDirectory(at: package, withIntermediateDirectories: true)
            let metadata = """
                # \(title)

                ## Subtitle
                \(draft.subtitle)

                ## Description
                \(draft.description)

                ## Keywords
                \(draft.keywords)

                ## Privacy policy URL
                \(draft.privacyPolicyURL)

                ## Data collection and privacy disclosures
                \(draft.privacyNotes)

                ## App Review notes
                \(draft.reviewNotes)
                """
            try metadata.write(to: package.appending(path: "Listing.md"), atomically: true, encoding: .utf8)
            let fastlane = package.appending(path: "fastlane", directoryHint: .isDirectory)
            let localized = fastlane.appending(path: "metadata/" + draft.listingLocale, directoryHint: .isDirectory)
            let review = fastlane.appending(path: "metadata/review_information", directoryHint: .isDirectory)
            let fastlaneScreenshots = fastlane.appending(path: "screenshots/" + draft.listingLocale, directoryHint: .isDirectory)
            for folder in [localized, review, fastlaneScreenshots] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
            let fields = ["name": draft.storeName ?? title, "subtitle": draft.subtitle, "description": draft.description,
                          "keywords": draft.keywords, "support_url": draft.supportURL ?? "", "privacy_url": draft.privacyPolicyURL]
            for (name, value) in fields {
                try value.write(to: localized.appending(path: name + ".txt"), atomically: true, encoding: .utf8)
            }
            try draft.reviewNotes.write(to: review.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
            try draft.privacyNotes.write(to: package.appending(path: "Privacy Review.md"), atomically: true, encoding: .utf8)
            try """
                # Fastlane metadata review
                The localized metadata and actual screenshots are ready for a review in your Fastlane project.
                Locale: \(draft.listingLocale).
                Confirm the app identifier, support and privacy URLs, screenshots, App Store Connect account, and the privacy questionnaire before any upload.
                No credentials or submission action are included. App icon assets are in the review package and the SwiftUI project.
                Fastlane deliver documentation: https://docs.fastlane.tools/actions/deliver/
                """.write(to: fastlane.appending(path: "README.md"), atomically: true, encoding: .utf8)
            try files.copyItem(at: iconURL,
                               to: package.appending(path: "AppIcon.png"))
            let target = package.appending(path: "Screenshots", directoryHint: .isDirectory)
            try files.createDirectory(at: target, withIntermediateDirectories: true)
            for screenshot in screenshots {
                try files.copyItem(at: screenshot, to: target.appending(path: screenshot.lastPathComponent))
                try files.copyItem(at: screenshot, to: fastlaneScreenshots.appending(path: screenshot.lastPathComponent))
            }
            try files.zipItem(at: package, to: archive)
            try files.removeItem(at: package)
            return archive
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    static func verifyForDevelopment() throws {
        let projectID = UUID()
        let package = StoreReleasePackage(projectID: projectID, title: "Release package test")
        let folder = try package.directory
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent().deletingLastPathComponent()) }
        let icon = folder.appending(path: "InputIcon.png")
        let screenshot = folder.appending(path: "InputScreenshot.png")
        try makeTestImage(at: icon, width: 1024, height: 1024)
        try makeTestImage(at: screenshot, width: 1179, height: 2556)
        try package.importIcon(icon)
        try package.importScreenshots([screenshot])
        let draft = StoreListingDraft(description: "A local test listing.",
                                      privacyPolicyURL: "https://example.com/privacy", privacyNotes: "Test fixture.", supportURL: "https://example.com/support")
        try package.save(draft)
        let zip = try package.export()
        defer { try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()) }
        let archive = try Archive(url: zip, accessMode: .read)
        guard try package.draft == draft, archive.contains(where: { $0.path.hasSuffix("/Listing.md") }),
              archive.contains(where: { $0.path.hasSuffix("/AppIcon.png") }),
              archive.contains(where: { $0.path.hasSuffix("/fastlane/metadata/en-US/description.txt") }),
              archive.contains(where: { $0.path.hasSuffix("/fastlane/metadata/en-US/support_url.txt") }),
              archive.contains(where: { $0.path.contains("/Screenshots/Screenshot-") }) else {
            throw Issue.incompletePackage
        }
    }

    private static func makeTestImage(at url: URL, width: Int, height: Int) throws {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Issue.invalidImage
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Issue.invalidImage }
    }

    private struct StoreImage {
        let data: Data
        let type: UTType
        let width: Int
        let height: Int
    }

    private func validate(_ file: URL) throws -> StoreImage {
        let scope = file.startAccessingSecurityScopedResource()
        defer { if scope { file.stopAccessingSecurityScopedResource() } }
        return try validate(Data(contentsOf: file))
    }

    private func validate(_ data: Data) throws -> StoreImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), type == .png || type == .jpeg,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = info[kCGImagePropertyPixelWidth as String] as? Int,
              let height = info[kCGImagePropertyPixelHeight as String] as? Int else { throw Issue.invalidImage }
        if info[kCGImagePropertyHasAlpha as String] as? Bool == true { throw Issue.transparentImage }
        return StoreImage(data: data, type: type, width: width, height: height)
    }

    private enum Issue: LocalizedError {
        case invalidIcon, invalidImage, transparentImage, missingMedia, incompletePackage
        var errorDescription: String? {
            switch self {
            case .invalidIcon: "Choose an opaque 1024 × 1024 PNG for the app icon."
            case .invalidImage: "Choose a PNG or JPEG image."
            case .transparentImage: "App Store images must be opaque. Export this image without an alpha channel."
            case .missingMedia: "Add the app icon and at least one screenshot before exporting."
            case .incompletePackage: "The review package did not contain the saved listing, app icon, and screenshot."
            }
        }
    }
}

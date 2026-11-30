#if os(iOS)
import Foundation

struct TerminalScreenshotTarget: Codable, Identifiable, Equatable {
    let hostID: UUID
    let session: [String]
    let hostName: String
    let sessionName: String

    var id: [String] { [hostID.uuidString] + session }
}

struct TerminalSharedScreenshot: Codable {
    let target: TerminalScreenshotTarget
    let png: Data
}

enum TerminalScreenshotInbox {
    static let group = "group.app.hakobs.gitkittie.terminal"

    enum Failure: LocalizedError {
        case unavailable
        case full
        case imageTooLarge

        var errorDescription: String? {
            switch self {
            case .unavailable: "Screenshot sharing storage is unavailable."
            case .full: "Open Terminal and finish sending the queued screenshots before adding another."
            case .imageTooLarge: "Choose an image that fits within 8 MB."
            }
        }
    }

    static func targets() throws -> [TerminalScreenshotTarget] {
        let file = try root().appending(path: "sessions.json")
        do { return try JSONDecoder().decode([TerminalScreenshotTarget].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    static func publish(_ targets: [TerminalScreenshotTarget]) throws {
        let file = try root().appending(path: "sessions.json")
        if (try? Self.targets()) == targets { return }
        try write(JSONEncoder().encode(targets), to: file)
    }

    static func enqueue(_ screenshot: TerminalSharedScreenshot) throws {
        guard try pendingFiles().count < 16 else { throw Failure.full }
        let filename = UUID().uuidString + ".json"
        try write(JSONEncoder().encode(screenshot), to: pendingFolder().appending(path: filename))
    }

    static func next(hostID: UUID, session: [String]) throws -> (URL, TerminalSharedScreenshot)? {
        for file in try pendingFiles() {
            let screenshot = try JSONDecoder().decode(TerminalSharedScreenshot.self, from: Data(contentsOf: file))
            if screenshot.target.hostID == hostID && screenshot.target.session == session { return (file, screenshot) }
        }
        return nil
    }

    static func finish(_ file: URL) throws { try FileManager.default.removeItem(at: file) }

    private static func pendingFiles() throws -> [URL] {
        let keys: [URLResourceKey] = [.creationDateKey, .isRegularFileKey]
        let files = try FileManager.default.contentsOfDirectory(at: pendingFolder(), includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])
        return try files.compactMap { file -> (URL, Date)? in
            let info = try file.resourceValues(forKeys: Set(keys))
            guard info.isRegularFile == true, file.pathExtension == "json" else { return nil }
            return (file, info.creationDate ?? .distantPast)
        }
        .sorted { ($0.1, $0.0.lastPathComponent) < ($1.1, $1.0.lastPathComponent) }
        .map(\.0)
    }

    private static func pendingFolder() throws -> URL {
        let folder = try root().appending(path: "Pending", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func root() throws -> URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw Failure.unavailable
        }
        return url
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
#endif

import Foundation

enum Formatting {
    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    @MainActor private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    @MainActor static func age(_ date: Date, now: Date = .now) -> String {
        if abs(now.timeIntervalSince(date)) < 60 { return "just now" }
        return relative.localizedString(for: date, relativeTo: now)
    }

    static func platformName(_ platform: String?) -> String {
        switch platform {
        case "ios": "iPhone & iPad"
        case "macos": "Mac"
        default: "Unknown platform"
        }
    }

    static func platformSymbol(_ platform: String?) -> String {
        switch platform {
        case "ios": "iphone"
        case "macos": "laptopcomputer"
        default: "questionmark.square.dashed"
        }
    }
}

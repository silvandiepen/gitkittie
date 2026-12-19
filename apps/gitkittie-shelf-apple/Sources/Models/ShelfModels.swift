import Foundation

/// The platform this build of Shelf runs on. Known at compile time, and what the server records at sign-in.
enum ViewerPlatform: String, Sendable, Equatable {
    case ios
    case macos

    static var current: ViewerPlatform {
        #if os(macOS)
        .macos
        #else
        .ios
        #endif
    }
}

/// The platform of a build on the shelf.
enum BuildPlatform: String, Sendable, Equatable {
    case ios
    case macos
}

struct ShelfBuild: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let app: String
    let channel: String
    let platform: String
    let version: String
    let build: String
    let bundleId: String
    let branch: String?
    let commit: String?
    let notes: String?
    let size: Int
    let sha256: String
    let filename: String
    let createdAt: Int
    /// Only on `/apps/:app/builds`; the latest list per app carries none.
    let downloadUrl: URL?
    let installUrl: URL?

    var buildPlatform: BuildPlatform? { BuildPlatform(rawValue: platform) }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(createdAt)) }
}

struct ShelfAppEntry: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let bundleId: String
    let platforms: [String]
    let latest: [ShelfBuild]

    var channels: [String] {
        let known = ["dev", "beta", "release"]
        let present = Set(latest.map(\.channel))
        return known.filter(present.contains)
    }
}

struct AppsResponse: Decodable, Sendable { let apps: [ShelfAppEntry] }
struct BuildsResponse: Decodable, Sendable { let builds: [ShelfBuild] }

struct ShelfDevice: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let createdAt: Int
    let lastUsedAt: Int?
    let manage: Bool
    let platform: String?
    let current: Bool

    var lastUsed: Date? { lastUsedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}
struct DevicesResponse: Decodable, Sendable { let devices: [ShelfDevice] }

struct ShelfToken: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let kind: String
    let manage: Bool
    let createdAt: Int
    let lastUsedAt: Int?
    let revokedAt: Int?
    let current: Bool

    var lastUsed: Date? { lastUsedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}
struct TokensResponse: Decodable, Sendable { let tokens: [ShelfToken] }

struct NewPushToken: Decodable, Sendable, Equatable {
    let id: String
    let name: String
    /// The secret. The server returns it once.
    let token: String
}

struct RetentionSetting: Decodable, Identifiable, Sendable, Equatable {
    let app: String
    let channel: String
    let keep: Int
    let custom: Bool

    var id: String { "\(app)/\(channel)" }
}
struct SettingsResponse: Decodable, Sendable {
    let defaultKeep: Int
    let retention: [RetentionSetting]
}

struct MeResponse: Decodable, Sendable, Equatable {
    let kind: String
    let name: String
    let id: String
    let manage: Bool
    let platform: String?
}

struct SignInResponse: Decodable, Sendable {
    let token: String
    let id: String
    let name: String
    let manage: Bool
    let platform: String?
}

struct InviteResponse: Decodable, Sendable, Equatable {
    let url: URL
    let name: String
    let manage: Bool
    let expiresAt: Int

    var expires: Date { Date(timeIntervalSince1970: TimeInterval(expiresAt)) }
}

struct OkResponse: Decodable, Sendable { let ok: Bool }

/// Who this app is on the shelf, after sign-in.
struct ShelfSession: Sendable, Equatable {
    let id: String
    let name: String
    let manage: Bool
    let platform: String?
}

/// How long an invitation lives, as the server accepts it (60 s to 7 days).
enum InviteLifetime: Int, CaseIterable, Identifiable, Sendable {
    case quarterHour = 900
    case hour = 3600
    case day = 86400
    case week = 604800

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .quarterHour: "15 minutes"
        case .hour: "1 hour"
        case .day: "24 hours"
        case .week: "7 days"
        }
    }
}

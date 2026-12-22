import Foundation

/// What this device can do with a build, relative to the platform it is viewed on. The same rule as
/// the server's `availability()` in apps/gitkittie-shelf/src/availability.ts.
enum Availability: Sendable, Equatable {
    /// Native here: Install on an iPhone or iPad, Download on a Mac.
    case primary
    /// Not for this device but usable elsewhere: an iOS build on a Mac (QR for a phone, or the .ipa).
    case secondary
    /// Cannot be installed from here and there is nothing to offer: a Mac build on an iPhone.
    case unavailable

    static func of(build: BuildPlatform?, viewer: ViewerPlatform) -> Availability {
        guard let build else { return .primary }
        if build.rawValue == viewer.rawValue { return .primary }
        return viewer == .macos ? .secondary : .unavailable
    }
}

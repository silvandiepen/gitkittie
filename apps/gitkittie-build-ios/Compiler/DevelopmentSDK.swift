import Foundation

/// Validates the actual inputs the on-device Swift frontend and linker need.
enum DevelopmentSDK {
    static func version(in directory: URL, minimumOS: String) throws -> String {
        let files = FileManager.default
        let sdk = directory.appending(path: "iPhoneOS.sdk", directoryHint: .isDirectory)
        let settingsURL = sdk.appending(path: "SDKSettings.json")
        guard files.isReadableFile(atPath: settingsURL.path) else {
            throw Failure("Choose a DevelopmentToolchain.zip containing iPhoneOS.sdk and SwiftResources.")
        }
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        guard let version = settings?["Version"] as? String,
              version.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression) != nil,
              let canonical = settings?["CanonicalName"] as? String,
              canonical.hasPrefix("iphoneos") else {
            throw Failure("The archive does not contain valid iPhoneOS SDK settings.")
        }
        guard version.compare(minimumOS, options: .numeric) != .orderedAscending else {
            throw Failure("The iPhoneOS \(version) SDK is older than the project's minimum iOS \(minimumOS). Import a newer compatible SDK.")
        }
        let required = [
            "iPhoneOS.sdk/System/Library/Frameworks/SwiftUI.framework/Modules/SwiftUI.swiftmodule",
            "iPhoneOS.sdk/System/Library/Frameworks/UIKit.framework/Modules/UIKit.swiftmodule",
            "iPhoneOS.sdk/System/Library/Frameworks/Foundation.framework/Modules/Foundation.swiftmodule",
            "iPhoneOS.sdk/usr/lib/swift",
            "iPhoneOS.sdk/usr/lib/libSystem.tbd",
            "SwiftResources/iphoneos",
            "SwiftResources/clang/include/module.modulemap",
            "SwiftResources/clang/lib/darwin/libclang_rt.ios.a"
        ]
        if let missing = required.first(where: { !files.isReadableFile(atPath: directory.appending(path: $0).path) }) {
            throw Failure("The development toolchain is incomplete. Missing \(missing). Choose the complete SDK and Swift compiler resources archive.")
        }
        return version
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

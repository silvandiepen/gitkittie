import Foundation
import ZIPFoundation

enum LocalSwiftBuild {
    static let ipaName = "Starter.ipa"

    enum Stage: Sendable { case compiling(cachedModules: Int), linking, packaging }

    static func run(sources: URL, toolchain: URL, output: URL, title: String, projectID: UUID,
                    progress: (@Sendable (Stage) -> Void)? = nil) throws -> URL {
        let files = FileManager.default
        let scratch = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: output, create: true)
        defer { try? files.removeItem(at: scratch) }
        let sourceFiles = try collectSources(in: sources)
        let minimumOS = BuildStarterKit.minimumOS
        let payload = scratch.appending(path: "Payload", directoryHint: .isDirectory)
        let app = payload.appending(path: "Starter.app", directoryHint: .isDirectory)
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        let executable = app.appending(path: "Starter")
        if IndependentSwiftProject.isSupported(in: sources) {
            try IndependentSwiftProject.validateManifest(in: sources, projectID: projectID)
            try IndependentSwiftProject.build(sources: sourceFiles, scratch: scratch, app: app, executable: executable,
                                              minimumOS: minimumOS, output: output, progress: progress)
        } else {
            let sdkVersion = try DevelopmentSDK.version(in: toolchain, minimumOS: BuildStarterKit.minimumOS)
            let sdk = toolchain.appending(path: "iPhoneOS.sdk", directoryHint: .isDirectory)
            let resources = toolchain.appending(path: "SwiftResources", directoryHint: .isDirectory)
            let object = scratch.appending(path: "Starter.o")
            let cache = toolchain.appending(path: "ModuleCache", directoryHint: .isDirectory)
            try files.createDirectory(at: cache, withIntermediateDirectories: true)
            let progressQueue = DispatchQueue(label: "app.gitkittie.build.compiler-progress")
            let timer = progress.map { callback -> DispatchSourceTimer in
                let source = DispatchSource.makeTimerSource(queue: progressQueue)
                source.schedule(deadline: .now(), repeating: .seconds(8))
                source.setEventHandler { callback(.compiling(cachedModules: cachedSwiftModules(in: cache))) }
                source.resume()
                return source
            }
            do {
                defer {
                    timer?.cancel()
                    progressQueue.sync {}
                }
                try invoke("xtool_swift_frontend_run", [
                "-c", "-parse-as-library", "-module-name", "Starter", "-target", "arm64-apple-ios" + minimumOS,
                "-sdk", sdk.path, "-resource-dir", resources.path, "-module-cache-path", cache.path,
                "-sdk-module-cache-path", cache.path, "-o", object.path,
                ] + sourceFiles.map(\.path), log: output.appending(path: "swift-compile.log"), stage: "Swift compilation")
            }

            progress?(.linking)
            try invoke("xtool_lld_macho_run", [
                "-arch", "arm64", "-platform_version", "ios", minimumOS, sdkVersion,
                "-syslibroot", sdk.path, "-L", sdk.appending(path: "usr/lib/swift").path,
                "-L", resources.appending(path: "iphoneos").path, "-rpath", "/usr/lib/swift",
                "-o", executable.path, object.path, "-lSystem", "-lswiftCore",
                resources.appending(path: "clang/lib/darwin/libclang_rt.ios.a").path,
                "-framework", "SwiftUI", "-framework", "UIKit", "-framework", "Foundation",
            ], log: output.appending(path: "swift-link.log"), stage: "Swift linking")
        }

        progress?(.packaging)
        let iconURL = sources.deletingLastPathComponent().appending(path: ProjectIcon.relativePath)
        let icon = files.fileExists(atPath: iconURL.path) ? try Data(contentsOf: iconURL) : try ProjectIcon.defaultPNG()
        for (name, size) in [("AppIcon60x60@2x.png", 120), ("AppIcon60x60@3x.png", 180), ("AppIcon.png", 1024)] {
            try ProjectIcon.normalize(icon, size: size).write(to: app.appending(path: name), options: .atomic)
        }
        let info: [String: Any] = [
            "CFBundleIdentifier": BuildStarterKit.bundleIdentifier(projectID: projectID),
            "CFBundleExecutable": "Starter",
            "CFBundleName": title,
            "CFBundleDisplayName": title,
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
            "CFBundlePackageType": "APPL",
            "CFBundleIcons": ["CFBundlePrimaryIcon": ["CFBundleIconFiles": ["AppIcon60x60"], "UIPrerenderedIcon": true]],
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "MinimumOSVersion": minimumOS,
            "UIDeviceFamily": [1],
            "CFBundleURLTypes": [["CFBundleURLSchemes": [launchScheme(projectID: projectID)]]],
            "UILaunchScreen": [String: String](),
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appending(path: "Info.plist"), options: .atomic)
        let manifest = sources.deletingLastPathComponent().appending(path: BuildStarterKit.privacyManifestName)
        if files.fileExists(atPath: manifest.path) {
            let contents = try Data(contentsOf: manifest)
            guard try PropertyListSerialization.propertyList(from: contents, options: [], format: nil) is [String: Any] else {
                throw Failure("The project's privacy manifest must be a property list dictionary.")
            }
            try contents.write(to: app.appending(path: BuildStarterKit.privacyManifestName), options: .atomic)
        }
        let ipa = scratch.appending(path: ipaName)
        try files.zipItem(at: payload, to: ipa)
        let destination = output.appending(path: ipaName)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: ipa)
        } else {
            try files.moveItem(at: ipa, to: destination)
        }
        return destination
    }

    static func launchScheme(projectID: UUID) -> String {
        "gitkittie-app-" + projectID.uuidString.lowercased()
    }

    static func installedToolchain() throws -> URL {
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
        return support.appending(path: "DevelopmentToolchain", directoryHint: .isDirectory)
    }

    static func installedSDKVersion() -> String? {
        guard let installed = try? installedToolchain() else { return nil }
        return try? DevelopmentSDK.version(in: installed, minimumOS: BuildStarterKit.minimumOS)
    }

    static func toolchainIsInstalled() -> Bool { installedSDKVersion() != nil }

    static func installToolchain(from archive: URL) throws -> URL {
        let files = FileManager.default
        let installed = try installedToolchain()
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: installed, create: true)
        defer { try? files.removeItem(at: staging) }
        let scoped = archive.startAccessingSecurityScopedResource()
        defer { if scoped { archive.stopAccessingSecurityScopedResource() } }
        try files.unzipItem(at: archive, to: staging)
        var unpacked = staging.appending(path: "DevelopmentToolchain", directoryHint: .isDirectory)
        _ = try DevelopmentSDK.version(in: unpacked, minimumOS: BuildStarterKit.minimumOS)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try unpacked.setResourceValues(attributes)
        if files.fileExists(atPath: installed.path) {
            _ = try files.replaceItemAt(installed, withItemAt: unpacked, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: unpacked, to: installed)
        }
        return installed
    }

    static func collectSources(in directory: URL) throws -> [URL] {
        let base = directory.resolvingSymlinksInPath().path
        let files = FileManager.default
        var enumerationError: Error?
        guard let paths = files.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                           options: [.skipsHiddenFiles], errorHandler: { _, error in
            enumerationError = error
            return false
        }) else { throw Failure("The Swift project sources folder could not be opened.") }

        var sources: [URL] = []
        for case let path as URL in paths where path.pathExtension == "swift" {
            let resource = try path.resourceValues(forKeys: [.isRegularFileKey])
            guard resource.isRegularFile == true, path.resolvingSymlinksInPath().path.hasPrefix(base + "/") else {
                throw Failure("A Swift source file is outside the project sources folder.")
            }
            sources.append(path)
        }
        if let enumerationError { throw enumerationError }
        guard !sources.isEmpty else { throw Failure("The project has no Swift source files.") }
        return sources.sorted { $0.path < $1.path }
    }

    private static func cachedSwiftModules(in cache: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "swiftmodule" }.count
    }

    private static func invoke(_ symbol: String, _ arguments: [String], log: URL, stage: String) throws {
        let result = CompilerRunner.invoke(symbol, arguments: arguments, diagnostics: log)
        if result != 0 {
            let diagnostic = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            throw Failure("\(stage) failed (\(result)). \(diagnostic.prefix(1400))")
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

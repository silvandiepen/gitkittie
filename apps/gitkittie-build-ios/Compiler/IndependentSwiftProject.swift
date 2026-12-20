import Foundation

/// An Embedded Swift project supplies its own configuration and validation
/// functions, with a C ABI boundary to our native UI framework.
enum IndependentSwiftProject {
    static let entryPoint = "IndependentProject.swift"
    static let manifestName = "IndependentProject.json"

    struct Manifest: Codable {
        let format: String
        let version: Int
        let title: String
        let bundleIdentifier: String
        let launchScheme: String

        init(projectID: UUID, title: String) {
            format = "gitkittie-embedded-swift"
            version = 1
            self.title = title
            bundleIdentifier = BuildStarterKit.bundleIdentifier(projectID: projectID)
            launchScheme = LocalSwiftBuild.launchScheme(projectID: projectID)
        }
    }

    static func manifest(projectID: UUID, title: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Manifest(projectID: projectID, title: title))
    }

    static func validateManifest(in sources: URL, projectID: UUID) throws {
        let path = sources.deletingLastPathComponent().appending(path: manifestName)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: path))
        let expected = Manifest(projectID: projectID, title: manifest.title)
        guard manifest.format == expected.format, manifest.version == expected.version else {
            throw Failure("This independent project uses an unsupported compiler manifest.")
        }
        guard manifest.bundleIdentifier == expected.bundleIdentifier, manifest.launchScheme == expected.launchScheme else {
            throw Failure("The independent project manifest identity does not match this workspace.")
        }
        guard FileManager.default.isReadableFile(atPath: sources.appending(path: entryPoint).path) else {
            throw Failure("The independent project is missing " + entryPoint + ".")
        }
    }

    static func isSupported(in sources: URL) -> Bool {
        FileManager.default.isReadableFile(atPath: sources.deletingLastPathComponent().appending(path: manifestName).path)
    }

    static var resources: URL? {
        Bundle.main.url(forResource: "IndependentSwiftResources", withExtension: nil)
    }

    static var framework: URL? {
        Bundle.main.privateFrameworksURL?.appending(path: "GitKittieNativeRuntime.framework", directoryHint: .isDirectory)
    }

    static var isAvailable: Bool {
        guard let resources, let framework else { return false }
        let files = FileManager.default
        return files.isReadableFile(atPath: resources.appending(path: "embedded/Swift.swiftmodule/arm64-apple-ios.swiftmodule").path)
            && files.isReadableFile(atPath: framework.appending(path: "GitKittieNativeRuntime").path)
    }

    static func build(sources: [URL], scratch: URL, app: URL, executable: URL, minimumOS: String, output: URL,
                      progress: (@Sendable (LocalSwiftBuild.Stage) -> Void)?) throws {
        guard isAvailable, let resources, let framework else {
            throw Failure("The bundled independent Swift compiler resources are incomplete.")
        }
        let files = FileManager.default
        let sdk = scratch.appending(path: "EmptySDK", directoryHint: .isDirectory)
        let cache = scratch.appending(path: "ModuleCache", directoryHint: .isDirectory)
        try files.createDirectory(at: sdk, withIntermediateDirectories: true)
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        let swiftObject = scratch.appending(path: "Project.o")
        progress?(.compiling(cachedModules: 0))
        try invoke("xtool_swift_frontend_run", [
            "-c", "-module-name", "IndependentProject", "-target", "arm64-apple-ios" + minimumOS,
            "-enable-experimental-feature", "Embedded", "-wmo", "-parse-as-library",
            "-resource-dir", resources.path, "-sdk", sdk.path, "-module-cache-path", cache.path,
            "-sdk-module-cache-path", cache.path, "-o", swiftObject.path,
        ] + sources.map(\.path), log: output.appending(path: "swift-compile.log"), stage: "Independent Swift compilation")

        let launcher = scratch.appending(path: "Launcher.c")
        let launcherObject = scratch.appending(path: "Launcher.o")
        try """
            extern const unsigned char *gk_project_configuration(int *);
            extern int gk_project_validate(const unsigned char *, int);
            extern int gk_project_test_count(void);
            extern const unsigned char *gk_project_test_name(int, int *);
            extern int gk_project_test_run(int);
            extern int gk_project_run(const unsigned char *(*)(int *), int (*)(const unsigned char *, int),
                                      int (*)(void), const unsigned char *(*)(int, int *), int (*)(int));
            int main(void) {
                return gk_project_run(gk_project_configuration, gk_project_validate, gk_project_test_count, gk_project_test_name, gk_project_test_run);
            }
            """.write(to: launcher, atomically: true, encoding: .utf8)
        try invoke("xtool_clang_frontend_run", ["-triple", "arm64-apple-ios" + minimumOS, "-emit-obj", "-x", "c",
            launcher.path, "-o", launcherObject.path], log: output.appending(path: "launcher-compile.log"), stage: "Launcher compilation")

        progress?(.linking)
        let stubs = try LocalBuildProof.linkStubs(in: scratch, includesEmbeddedSwift: true, usesNativeRuntime: true)
        try invoke("xtool_lld_macho_run", [
            "-arch", "arm64", "-platform_version", "ios", minimumOS, minimumOS, "-e", "_main",
            "-rpath", "@executable_path/Frameworks", "-o", executable.path, launcherObject.path, swiftObject.path,
        ] + stubs.map(\.path), log: output.appending(path: "swift-link.log"), stage: "Independent Swift linking")
        let frameworks = app.appending(path: "Frameworks", directoryHint: .isDirectory)
        try files.createDirectory(at: frameworks, withIntermediateDirectories: true)
        try files.copyItem(at: framework, to: frameworks.appending(path: framework.lastPathComponent))
    }

    private static func invoke(_ symbol: String, _ arguments: [String], log: URL, stage: String) throws {
        let status = CompilerRunner.invoke(symbol, arguments: arguments, diagnostics: log)
        guard status == 0 else {
            let diagnostic = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            throw Failure("\(stage) failed (\(status)). \(diagnostic.prefix(1400))")
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

import Foundation
import ZIPFoundation

enum LocalBuildProof {
    static let bundleID = "app.hakobs.gitkittie.build.sample"
    static let defaultTitle = "Built on this iPhone"
    private static let ipaName = "Sample.ipa"

    static func exportedIPA(projectID: UUID? = nil) -> URL? {
        let files = FileManager.default
        guard let output = try? outputDirectory(projectID: projectID, create: false) else { return nil }
        let ipa = output.appending(path: ipaName)
        return files.fileExists(atPath: ipa.path) ? ipa : nil
    }

    static func outputDirectory(projectID: UUID?, create: Bool = true) throws -> URL {
        let files = FileManager.default
        let documents = try files.url(for: .documentDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: create)
        guard let projectID else { return documents }
        let output = documents.appending(path: "BuildProjects", directoryHint: .isDirectory)
            .appending(path: projectID.uuidString, directoryHint: .isDirectory)
        if create { try files.createDirectory(at: output, withIntermediateDirectories: true) }
        return output
    }

    static func supportsTitle(_ title: String) -> Bool {
        !title.trimmingCharacters(in: .whitespaces).isEmpty &&
            title.range(of: #"\A[a-zA-Z0-9 .!-]{1,48}\z"#, options: .regularExpression) != nil
    }

    static func sourceText(label: String) throws -> String {
        guard supportsTitle(label) else { throw BuildFailure("Enter a valid sample title before building.") }
        guard let template = Bundle.main.url(forResource: "SampleApp", withExtension: "txt") else {
            throw BuildFailure("The sample source is missing from the proof bundle.")
        }
        let text = try String(contentsOf: template, encoding: .utf8)
        return text.replacingOccurrences(of: defaultTitle, with: label)
    }

    static func run(label: String, projectID: UUID? = nil) -> String {
        guard supportsTitle(label) else { return "Enter a valid sample title before building." }
        do {
            let documents = try outputDirectory(projectID: projectID)
            let receipt = documents.appending(path: "build-result.txt")
            let result: String
            do {
                try build(in: documents, label: label, projectID: projectID)
                var usage = rusage()
                _ = getrusage(RUSAGE_SELF, &usage)
                result = "Built Sample.app on this iPhone. Label: \(label). Peak RSS \(usage.ru_maxrss) bytes."
            } catch {
                result = error.localizedDescription
            }
            try (result + "\n").write(to: receipt, atomically: true, encoding: .utf8)
            return result
        } catch { return error.localizedDescription }
    }

    static func independentSwiftProjectID(createIfMissing: Bool = true, form: Bool = false) throws -> UUID {
        let documents = try outputDirectory(projectID: nil)
        let identity = documents.appending(path: form ? "independent-form-project-id.txt" : "independent-swift-project-id.txt")
        if FileManager.default.fileExists(atPath: identity.path) {
            guard let id = UUID(uuidString: try String(contentsOf: identity, encoding: .utf8)) else {
                throw BuildFailure("Could not read the independent Swift test project identity.")
            }
            return id
        }
        guard createIfMissing else { throw BuildFailure("No independent Swift test project has been created.") }
        let id = UUID()
        try id.uuidString.write(to: identity, atomically: true, encoding: .utf8)
        return id
    }

    static func buildIndependentSwift(useSwiftUI: Bool = false) throws -> (ipa: URL, projectID: UUID) {
        let documents = try outputDirectory(projectID: nil)
        guard let resources = Bundle.main.url(forResource: "IndependentSwiftResources", withExtension: nil) else {
            throw BuildFailure("The bundled open Swift compiler resources are missing.")
        }
        let output = documents.appending(path: useSwiftUI ? "IndependentSwiftUIProof" : "IndependentSwiftProof", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let id = try independentSwiftProjectID()
        let runtime = useSwiftUI ? Bundle.main.privateFrameworksURL?.appending(path: "GitKittieNativeRuntime.framework", directoryHint: .isDirectory) : nil
        if useSwiftUI {
            guard let runtime, FileManager.default.isReadableFile(atPath: runtime.appending(path: "GitKittieNativeRuntime").path) else {
                throw BuildFailure("The bundled native SwiftUI runtime is missing.")
            }
        }
        try build(in: output, label: useSwiftUI ? "Independent SwiftUI" : "Independent Swift", projectID: id,
                  independentSwiftResources: resources, nativeRuntime: runtime)
        return (output.appending(path: ipaName), id)
    }

    private static func build(in documents: URL, label: String, projectID: UUID?, independentSwiftResources: URL? = nil,
                              nativeRuntime: URL? = nil) throws {
        let files = FileManager.default
        let scratch = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: documents, create: true)
        defer { try? files.removeItem(at: scratch) }
        let source = scratch.appending(path: "SampleApp.m")
        let object = scratch.appending(path: "SampleApp.o")
        let minimumOS = independentSwiftResources == nil ? "17.0" : "18.0"
        var clangArguments = ["-triple", "arm64-apple-ios" + minimumOS, "-emit-obj"]
        if nativeRuntime != nil {
            let launcher = """
                extern int gk_count(int);
                extern int gk_runtime_run(int);
                int main(void) { return gk_runtime_run(gk_count(41)); }
                """
            try launcher.write(to: source, atomically: true, encoding: .utf8)
            clangArguments += ["-x", "c"]
        } else {
            try sourceText(label: label).write(to: source, atomically: true, encoding: .utf8)
            clangArguments += ["-fobjc-runtime=ios-" + minimumOS, "-x", "objective-c"]
            if independentSwiftResources != nil { clangArguments += ["-D", "GITKITTIE_INDEPENDENT_SWIFT=1"] }
        }
        clangArguments += [source.path, "-o", object.path]
        try invoke("xtool_clang_frontend_run", clangArguments,
                   diagnostics: documents.appending(path: "compile.log"), stage: "Compilation")

        var objects = [object.path]
        if let resources = independentSwiftResources {
            let swiftSource = scratch.appending(path: "IndependentLogic.swift")
            let swiftObject = scratch.appending(path: "IndependentLogic.o")
            let emptySDK = scratch.appending(path: "EmptySDK", directoryHint: .isDirectory)
            let moduleCache = scratch.appending(path: "ModuleCache", directoryHint: .isDirectory)
            try files.createDirectory(at: emptySDK, withIntermediateDirectories: true)
            try files.createDirectory(at: moduleCache, withIntermediateDirectories: true)
            try Data("@_cdecl(\"gk_count\") public func count(_ value: Int32) -> Int32 { value &+ 1 }\n".utf8)
                .write(to: swiftSource, options: .atomic)
            try invoke("xtool_swift_frontend_run", [
                "-c", "-module-name", "IndependentLogic", "-target", "arm64-apple-ios" + minimumOS,
                "-enable-experimental-feature", "Embedded", "-wmo", "-parse-as-library",
                "-resource-dir", resources.path, "-sdk", emptySDK.path,
                "-module-cache-path", moduleCache.path, "-sdk-module-cache-path", moduleCache.path,
                swiftSource.path, "-o", swiftObject.path,
            ], diagnostics: documents.appending(path: "independent-swift-compile.log"), stage: "Independent Swift compilation")
            objects.append(swiftObject.path)
        }

        let payload = scratch.appending(path: "Payload", directoryHint: .isDirectory)
        let app = payload.appending(path: "Sample.app", directoryHint: .isDirectory)
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        let libraries = try linkStubs(in: scratch, includesEmbeddedSwift: independentSwiftResources != nil, usesNativeRuntime: nativeRuntime != nil)
        var linkerArguments = ["-arch", "arm64", "-platform_version", "ios", minimumOS, minimumOS, "-e", "_main",
                               "-o", app.appending(path: "Sample").path]
        if let nativeRuntime {
            let frameworks = app.appending(path: "Frameworks", directoryHint: .isDirectory)
            try files.createDirectory(at: frameworks, withIntermediateDirectories: true)
            try files.copyItem(at: nativeRuntime, to: frameworks.appending(path: nativeRuntime.lastPathComponent))
            linkerArguments += ["-rpath", "@executable_path/Frameworks"]
        }
        try invoke("xtool_lld_macho_run", linkerArguments + objects + libraries.map(\.path),
                   diagnostics: documents.appending(path: "link.log"), stage: "Linking")
        var info: [String: Any] = [
            "CFBundleIdentifier": projectID.map { independentSwiftResources == nil ? bundleID + "." + $0.uuidString.lowercased() : BuildStarterKit.bundleIdentifier(projectID: $0) } ?? bundleID,
            "CFBundleExecutable": "Sample",
            "CFBundleName": label,
            "CFBundleDisplayName": label,
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "0.1.0",
            "CFBundlePackageType": "APPL",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "MinimumOSVersion": minimumOS,
            "UIDeviceFamily": [1],
            "UILaunchScreen": [String: String](),
        ]
        if independentSwiftResources != nil, let projectID {
            info["CFBundleURLTypes"] = [["CFBundleURLSchemes": [LocalSwiftBuild.launchScheme(projectID: projectID)]]]
        }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appending(path: "Info.plist"), options: .atomic)
        let ipa = scratch.appending(path: ipaName)
        try files.zipItem(at: payload, to: ipa)
        for artifact in [app, ipa] {
            let output = documents.appending(path: artifact.lastPathComponent)
            if files.fileExists(atPath: output.path) {
                _ = try files.replaceItemAt(output, withItemAt: artifact)
            } else {
                try files.moveItem(at: artifact, to: output)
            }
        }
    }

    private static func invoke(_ symbol: String, _ arguments: [String], diagnostics: URL, stage: String) throws {
        let status = CompilerRunner.invoke(symbol, arguments: arguments, diagnostics: diagnostics)
        guard status == 0 else {
            let detail = (try? String(contentsOf: diagnostics, encoding: .utf8)) ?? ""
            throw BuildFailure("\(stage) failed (\(status)). \(detail.prefix(600))")
        }
    }

    // Text-based linker descriptions of the public dynamic symbols used by the sample.
    // The corresponding implementations are supplied by iOS when the sample launches.
    static func linkStubs(in directory: URL, includesEmbeddedSwift: Bool, usesNativeRuntime: Bool) throws -> [URL] {
        let swiftSymbols = includesEmbeddedSwift ? ["___stack_chk_fail", "___stack_chk_guard", "_free", "_memmove", "_posix_memalign", "_putchar"] : []
        var libraries: [(String, [String], [String])] = [("/usr/lib/libSystem.B.dylib", swiftSymbols, [])]
        if usesNativeRuntime {
            libraries.append(("@rpath/GitKittieNativeRuntime.framework/GitKittieNativeRuntime", ["_gk_runtime_run", "_gk_project_run"], []))
        } else {
            libraries += [
            ("/usr/lib/libobjc.A.dylib", ["__objc_empty_cache", "_objc_alloc", "_objc_alloc_init",
                                          "_objc_autoreleasePoolPop", "_objc_autoreleasePoolPush", "_objc_msgSend"], []),
            ("/System/Library/Frameworks/Foundation.framework/Foundation", ["_NSHomeDirectory"], includesEmbeddedSwift ? ["NSObject", "NSString"] : ["NSObject"]),
            ("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", ["___CFConstantStringClassReference"], []),
            ("/System/Library/Frameworks/UIKit.framework/UIKit", ["_UIApplicationMain"],
             ["UIColor", "UILabel", "UIScreen", "UIViewController", "UIWindow"]),
            ]
        }
        return try libraries.map { installName, symbols, classes in
            let stub = directory.appending(path: URL(fileURLWithPath: installName).lastPathComponent + ".tbd")
            let contents = """
            --- !tapi-tbd
            tbd-version: 4
            targets: [ arm64-ios ]
            install-name: '\(installName)'
            exports:
              - targets: [ arm64-ios ]
                symbols: [ \(symbols.joined(separator: ", ")) ]
                objc-classes: [ \(classes.joined(separator: ", ")) ]
            ...
            """ + "\n"
            try contents.write(to: stub, atomically: true, encoding: .utf8)
            return stub
        }
    }
}

private struct BuildFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

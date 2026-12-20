import Foundation

struct ProjectSourceDraft: Decodable {
    static let schema = """
        {"type":"object","properties":{"summary":{"type":"string"},
        "questions":{"type":"array","items":{"type":"string"}},
        "files":{"type":"array","items":{"type":"object","properties":{
        "path":{"type":"string"},"content":{"type":"string"}},
        "required":["path","content"],"additionalProperties":false}}},
        "required":["summary","questions","files"],"additionalProperties":false}
        """

    static let instructions = """
        Implement the requested first usable SwiftUI iPhone app from the approved brief, architecture,
        testing, and feedback notes. The context includes the existing source and native iOS skill.
        Return complete Swift source content for every new or changed file. Paths are relative to the
        SwiftUI Sources folder (for example StarterApp.swift or Views/CalculatorView.swift).
        Preserve the existing app entry point, user data storage keys, and unrelated changes.
        Preserve ProjectTestRunner.swift and the app root .onOpenURL { ProjectTestRunner.handle($0) }.
        Update ProjectTests.swift with substantive deterministic tests for the actual implemented behavior, using
        ProjectTestCase(name:passed:) and @MainActor enum ProjectTests { static func run() -> [ProjectTestCase] }.
        Exercise real model logic and isolated persistence, never mutate the user's data while testing. If this is
        an older starter, add the same test entry point and ProjectTests.swift. The runner is installed by the builder.
        Restore any empty starter file using the original reference as guidance.
        Use SwiftUI, Foundation, and UIKit APIs supported by the local iPhone compiler.
        If essential information is missing, return focused questions and no files.
        Otherwise return the changed files, a concise summary, and an empty questions array.
        GitKittie Build applies the returned source and runs the compiler automatically.
        """

    static let independentInstructions = """
        Implement the approved brief using the current Embedded Swift project. Its source supplies
        configuration and model logic to GitKittie's precompiled native SwiftUI runtime through
        gk_project_configuration and gk_project_validate. Preserve both exported functions and the ABI.
        Configuration is UTF-8 JSON with layout ("form" or "checklist"), title, detailTitle,
        actionTitle, fields (each has id, label, placeholder), and appearance. Forms support text, number,
        toggle, and choice field kinds. Set kind to "number", "toggle", or "choice" for these controls;
        absent kind means multiline text. Choice fields require a nonempty choices array of distinct strings.
        Use optional initialValue (a string), "true"/"false" for toggles, and a valid choice or finite number
        for the related controls. Each value is stored by stable field ID and passed to project validation.
        A form has a detail screen displaying saved values. A checklist has one text field for entering
        new items, a list of independent items and an item detail screen with a completion toggle.
        Checklist labels are listTitle, emptyText and completionTitle. Preserve layout and stable field
        IDs and field kinds to retain user data between builds.
        Preserve the three exported test functions in ProjectTests.swift and update them to exercise
        real project rules. Test count must be 1...27 for a checklist, 1...28 for a form with typed controls,
        or 1...29 for a text-only form. Test names
        must be unique, and each test returns 1 on success or 0 on failure.
        Use the Embedded Swift language subset, without imports of Apple frameworks. Swift String and
        Foundation APIs are unavailable. For text literals passed to C callbacks use an explicitly typed
        StaticString local, then its utf8Start and utf8CodeUnitCount. A bare string literal does not
        have those members. Follow the existing starter's patterns and preserve passing tests.
        Keep source paths relative to Sources. Return whole Swift files for changes.
        If the required feature exceeds this runtime's current controls, explain the limitation under
        questions and return no files. Do not add unavailable APIs or fake behavior.
        """

    struct Source: Decodable {
        let path: String
        let content: String
    }

    let summary: String
    let questions: [String]
    let files: [Source]

    func apply(to sources: URL) throws -> [String] {
        guard !files.isEmpty else { return [] }
        let manager = FileManager.default
        let scratch = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: sources, create: true)
        defer { try? manager.removeItem(at: scratch) }
        let staged = scratch.appending(path: "Sources", directoryHint: .isDirectory)
        try manager.copyItem(at: sources, to: staged)
        let stagedRoot = staged.resolvingSymlinksInPath().path + "/"
        var seen = Set<String>()
        var changed: [String] = []
        for file in files {
            let components = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty, components.allSatisfy({
                !$0.isEmpty && !$0.hasPrefix(".") &&
                    !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0 == "\\" }
            }), (file.path as NSString).pathExtension == "swift",
                seen.insert(file.path.lowercased()).inserted,
                !file.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SourceError.invalidFile(file.path)
            }
            let destination = staged.appending(path: file.path)
            guard destination.resolvingSymlinksInPath().path.hasPrefix(stagedRoot) else {
                throw SourceError.invalidFile(file.path)
            }
            let contents = Data(file.content.utf8)
            if (try? Data(contentsOf: destination)) == contents { continue }
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: destination, options: .atomic)
            changed.append(file.path)
        }
        if !changed.isEmpty {
            _ = try manager.replaceItemAt(sources, withItemAt: staged, options: .usingNewMetadataOnly)
        }
        return changed.sorted()
    }

    private enum SourceError: LocalizedError {
        case invalidFile(String)

        var errorDescription: String? {
            switch self {
            case .invalidFile(let path): "Codex returned an invalid Swift source path or empty content (\(path))."
            }
        }
    }
}

import Foundation

enum BuildStarterKit: String, Codable, Identifiable, CaseIterable {
    case independentNotebook, independentChecklist, independentForm, swiftUIiPhone, swiftUIChecklist

    static let minimumOS = "18.0"

    static func bundleIdentifier(projectID: UUID) -> String {
        "app.gitkittie.generated." + projectID.uuidString.lowercased()
    }

    var id: String { rawValue }
    var name: String {
        switch self {
        case .swiftUIiPhone: "SwiftUI for iPhone — Notebook"
        case .swiftUIChecklist: "SwiftUI for iPhone — Checklist"
        case .independentNotebook: "Native Notebook — bundled compiler (experimental)"
        case .independentChecklist: "Native Checklist — bundled compiler (experimental)"
        case .independentForm: "Native Form — bundled compiler (experimental)"
        }
    }
    var requiresDevelopmentSDK: Bool { self == .swiftUIiPhone || self == .swiftUIChecklist }
    var root: String { "GitKittieBuild/SwiftUIStarter" }
    var sources: String { root + "/Sources" }
    var manifestPath: String { root + "/" + (requiresDevelopmentSDK ? "project.yml" : IndependentSwiftProject.manifestName) }
    var entryPoint: String { requiresDevelopmentSDK ? "StarterApp.swift" : IndependentSwiftProject.entryPoint }

    static let privacyManifestName = "PrivacyInfo.xcprivacy"
    var privacyManifestPath: String { root + "/" + Self.privacyManifestName }
    static let starterPrivacyManifest = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>NSPrivacyAccessedAPITypes</key>
            <array>
                <dict>
                    <key>NSPrivacyAccessedAPIType</key>
                    <string>NSPrivacyAccessedAPICategoryUserDefaults</string>
                    <key>NSPrivacyAccessedAPITypeReasons</key>
                    <array><string>CA92.1</string></array>
                </dict>
            </array>
        </dict>
        </plist>
        """.utf8)

    func files(projectID: UUID, title: String, appearance: BuildAppearance = .standard) throws -> [String: Data] {
        if !requiresDevelopmentSDK {
            return try independentFiles(projectID: projectID, title: title, appearance: appearance)
        }
        let quotedTitle = String(decoding: try JSONEncoder().encode(title), as: UTF8.self)
        let project = """
            name: Starter
            options:
              deploymentTarget:
                iOS: "\(Self.minimumOS)"
            targets:
              Starter:
                type: application
                platform: iOS
                sources:
                  - Sources
                  - Assets.xcassets
                  - path: PrivacyInfo.xcprivacy
                    buildPhase: resources
                settings:
                  base:
                    PRODUCT_BUNDLE_IDENTIFIER: \(Self.bundleIdentifier(projectID: projectID))
                    GENERATE_INFOPLIST_FILE: YES
                    ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
                    INFOPLIST_KEY_CFBundleDisplayName: \(quotedTitle)
                    INFOPLIST_KEY_UILaunchScreen_Generation: YES
                    TARGETED_DEVICE_FAMILY: "1"
                info:
                  path: Info.plist
                  properties:
                    CFBundleURLTypes:
                      - CFBundleURLSchemes:
                          - gitkittie-app-\(projectID.uuidString.lowercased())
            """
        let font = appearance.typeface == .system ? ".default" : "." + appearance.typeface.rawValue
        let colorScheme = appearance.mode == .system ? "nil" : "." + appearance.mode.rawValue
        let accent = appearance.accent.map { value in
            "Color(red: Double(\(value >> 16)) / 255, green: Double(\((value >> 8) & 255)) / 255, blue: Double(\(value & 255)) / 255)"
        } ?? "nil"
        let container = appearance.corners.radius.map { radius in
            ".background(.background, in: RoundedRectangle(cornerRadius: \(radius)))"
        } ?? ".background(.background, in: .rect(cornerRadius: 12))"
        let entryPoint = #"""
            import SwiftUI

            @main
            struct StarterApp: App {
                var body: some Scene {
                    WindowGroup {
                        StarterHome()
                            .fontDesign(\#(font))
                            .tint(\#(accent))
                            .preferredColorScheme(\#(colorScheme))
                            .controlSize(.\#(appearance.sizing.controlSize))
                            .onOpenURL { ProjectTestRunner.handle($0) }
                    }
                }
            }
            """#
        let content: String
        let tests: String
        switch self {
        case .swiftUIiPhone:
            content = #"""
            struct StarterHome: View {
                @AppStorage(NoteRules.storageKey) private var note = ""

                var body: some View {
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: \#(appearance.sizing.spacing)) {
                                Text("Your note").font(.headline)
                                TextField("Write a note", text: $note, axis: .vertical)
                                    .lineLimit(4...12)
                                    .padding()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    \#(container)
                                NavigationLink("View Note") {
                                    Text(note)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding()
                                        .navigationTitle("Note")
                                }
                                .buttonStyle(.bordered)
                                .disabled(!NoteRules.canView(note))
                            }
                            .padding(\#(appearance.sizing.spacing))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .background(Color(uiColor: .systemGroupedBackground))
                        .navigationTitle(Text(verbatim: \#(quotedTitle)))
                    }
                }
            }

            enum NoteRules {
                static let storageKey = "starter.note"
                static func canView(_ text: String) -> Bool {
                    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
            }
            """#
            tests = #"""
            import Foundation

            @MainActor
            enum ProjectTests {
                static func run() -> [ProjectTestCase] {
                    var results = [
                        ProjectTestCase(name: "Empty notes cannot be opened", passed: !NoteRules.canView("")),
                        ProjectTestCase(name: "Whitespace-only notes cannot be opened", passed: !NoteRules.canView(" \n")),
                        ProjectTestCase(name: "Written notes can be opened", passed: NoteRules.canView("A saved note"))
                    ]
                    let suite = "GitKittieBuildTests." + UUID().uuidString
                    if let store = UserDefaults(suiteName: suite) {
                        defer { store.removePersistentDomain(forName: suite) }
                        store.set("A saved note", forKey: NoteRules.storageKey)
                        let reloaded = UserDefaults(suiteName: suite)?.string(forKey: NoteRules.storageKey)
                        results.append(ProjectTestCase(name: "Reloaded note matches saved note", passed: reloaded == "A saved note"))
                    } else {
                        results.append(ProjectTestCase(name: "Isolated persistence store opens", passed: false))
                    }
                    return results
                }
            }
            """#
        case .independentNotebook, .independentChecklist, .independentForm:
            return try independentFiles(projectID: projectID, title: title, appearance: appearance)
        case .swiftUIChecklist:
            content = #"""
            struct StarterHome: View {
                @AppStorage(ChecklistRules.storageKey) private var savedItems = Data()
                @State private var newTitle = ""
                @State private var items: [ChecklistItem] = []
                @State private var loaded = false
                @State private var error: String?

                var body: some View {
                    NavigationStack {
                        List {
                            Section("Add an item") {
                                TextField("New item", text: $newTitle)
                                    .onSubmit(addItem)
                                Button("Add Item", systemImage: "plus", action: addItem)
                                    .disabled(!loaded || ChecklistRules.title(newTitle).isEmpty)
                            }
                            Section("Checklist") {
                                if items.isEmpty {
                                    Text("Add your first item to get started.")
                                        .foregroundStyle(.secondary)
                                }
                                ForEach(items) { item in
                                    NavigationLink {
                                        Form {
                                            Section {
                                                Text(item.title)
                                                Toggle("Completed", isOn: Binding(
                                                    get: { items.first(where: { $0.id == item.id })?.completed ?? false },
                                                    set: { value in
                                                        var updated = items
                                                        ChecklistRules.setCompleted(value, id: item.id, in: &updated)
                                                        save(updated)
                                                    }
                                                ))
                                                .disabled(!loaded)
                                                if let error { Text(error).foregroundStyle(.red) }
                                            }
                                        }
                                        .navigationTitle("Item")
                                    } label: {
                                        Label(item.title, systemImage: item.completed ? "checkmark.circle.fill" : "circle")
                                            .accessibilityValue(item.completed ? "Completed" : "Not completed")
                                    }
                                }
                            }
                            if let error {
                                Section {
                                    Text(error).foregroundStyle(.red)
                                    if !loaded { Button("Retry Loading", action: loadItems) }
                                }
                            }
                        }
                        .navigationTitle(Text(verbatim: \#(quotedTitle)))
                    }
                    .task { if !loaded { loadItems() } }
                }

                private func loadItems() {
                    do {
                        items = try ChecklistRules.decode(savedItems)
                        loaded = true
                        error = nil
                    } catch { self.error = "Could not load the saved checklist. \(error.localizedDescription)" }
                }

                @discardableResult
                private func save(_ updated: [ChecklistItem]) -> Bool {
                    guard loaded else { return false }
                    do {
                        savedItems = try ChecklistRules.encode(updated)
                        items = updated
                        error = nil
                        return true
                    } catch {
                        self.error = "Could not save the checklist. \(error.localizedDescription)"
                        return false
                    }
                }

                private func addItem() {
                    var updated = items
                    guard loaded, ChecklistRules.add(newTitle, to: &updated), save(updated) else { return }
                    newTitle = ""
                }
            }

            struct ChecklistItem: Codable, Identifiable, Equatable {
                var id = UUID()
                var title: String
                var completed = false
            }

            enum ChecklistRules {
                static let storageKey = "starter.checklist"

                static func title(_ text: String) -> String {
                    text.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                @discardableResult
                static func add(_ text: String, to items: inout [ChecklistItem]) -> Bool {
                    let value = title(text)
                    guard !value.isEmpty else { return false }
                    items.append(ChecklistItem(title: value))
                    return true
                }

                static func setCompleted(_ value: Bool, id: UUID, in items: inout [ChecklistItem]) {
                    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
                    items[index].completed = value
                }

                static func encode(_ items: [ChecklistItem]) throws -> Data {
                    try JSONEncoder().encode(items)
                }

                static func decode(_ data: Data) throws -> [ChecklistItem] {
                    guard !data.isEmpty else { return [] }
                    return try JSONDecoder().decode([ChecklistItem].self, from: data)
                }
            }
            """#
            tests = #"""
            import Foundation

            @MainActor
            enum ProjectTests {
                static func run() -> [ProjectTestCase] {
                    var items: [ChecklistItem] = []
                    let rejectsBlank = !ChecklistRules.add(" \n", to: &items) && items.isEmpty
                    let addsItem = ChecklistRules.add(" Pack lunch ", to: &items)
                    let addsSecond = ChecklistRules.add("Take keys", to: &items)
                    var results = [
                        ProjectTestCase(name: "Blank items are rejected", passed: rejectsBlank),
                        ProjectTestCase(name: "New item titles are trimmed", passed: addsItem && items.first?.title == "Pack lunch"),
                        ProjectTestCase(name: "Items have independent identities", passed: addsSecond && items.count == 2 && items.first?.id != items.last?.id)
                    ]
                    do {
                        _ = try ChecklistRules.decode(Data("invalid checklist JSON".utf8))
                        results.append(ProjectTestCase(name: "Invalid saved data is reported", passed: false))
                    } catch {
                        results.append(ProjectTestCase(name: "Invalid saved data is reported", passed: true))
                    }
                    if let first = items.first {
                        ChecklistRules.setCompleted(true, id: first.id, in: &items)
                        results.append(ProjectTestCase(name: "Completing an item leaves other items unchanged", passed: items.first?.completed == true && items.last?.completed == false))
                    }
                    let suite = "GitKittieBuildTests." + UUID().uuidString
                    if let store = UserDefaults(suiteName: suite) {
                        defer { store.removePersistentDomain(forName: suite) }
                        do {
                            store.set(try ChecklistRules.encode(items), forKey: ChecklistRules.storageKey)
                            let data = UserDefaults(suiteName: suite)?.data(forKey: ChecklistRules.storageKey) ?? Data()
                            let reloaded = try ChecklistRules.decode(data)
                            results.append(ProjectTestCase(name: "Reloaded checklist preserves order and completion", passed: reloaded == items))
                        } catch {
                            results.append(ProjectTestCase(name: "Reloaded checklist preserves order and completion", passed: false))
                        }
                    } else {
                        results.append(ProjectTestCase(name: "Isolated persistence store opens", passed: false))
                    }
                    return results
                }
            }
            """#
        }
        let source = entryPoint + "\n\n" + content
        return [
            root + "/project.yml": Data((project + "\n").utf8),
            privacyManifestPath: Self.starterPrivacyManifest,
            root + "/Sources/StarterApp.swift": Data((source + "\n").utf8),
            root + "/Sources/ProjectTestRunner.swift": Data(ProjectTestRequest.runnerSource.utf8),
            root + "/Sources/ProjectTests.swift": Data(tests.utf8),
            root + "/" + ProjectIcon.relativePath: try ProjectIcon.defaultPNG(),
            root + "/" + ProjectIcon.catalogPath: ProjectIcon.catalog
        ]
    }
    private func independentFiles(projectID: UUID, title: String, appearance: BuildAppearance) throws -> [String: Data] {
        let accent = appearance.accent.map { String(format: "%06X", $0) } ?? ""
        let source: String
        let tests: String
        switch self {
        case .independentChecklist:
            source = try IndependentSwiftProjectSource.checklist(title: title, typeface: appearance.typeface.rawValue,
                                                                  mode: appearance.mode.rawValue, accent: accent, sizing: appearance.sizing.rawValue)
            tests = IndependentSwiftProjectSource.checklistTests
        case .independentForm:
            source = try IndependentSwiftProjectSource.form(title: title, typeface: appearance.typeface.rawValue,
                                                             mode: appearance.mode.rawValue, accent: accent, sizing: appearance.sizing.rawValue)
            tests = IndependentSwiftProjectSource.formTests
        default:
            source = try IndependentSwiftProjectSource.notebook(title: title, typeface: appearance.typeface.rawValue,
                                                                 mode: appearance.mode.rawValue, accent: accent, sizing: appearance.sizing.rawValue)
            tests = IndependentSwiftProjectSource.notebookTests
        }
        let manifest = try IndependentSwiftProject.manifest(projectID: projectID, title: title)
        return [
            manifestPath: manifest,
            privacyManifestPath: Self.starterPrivacyManifest,
            root + "/Sources/" + IndependentSwiftProject.entryPoint: Data(source.utf8),
            root + "/Sources/ProjectTests.swift": Data(tests.utf8),
            root + "/" + ProjectIcon.relativePath: try ProjectIcon.defaultPNG(),
            root + "/" + ProjectIcon.catalogPath: ProjectIcon.catalog
        ]
    }

}

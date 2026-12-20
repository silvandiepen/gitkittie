import SwiftUI
import UIKit

/// The generated executable supplies these callbacks. The framework owns the
/// system UI and storage, while the project's Swift code owns its content and rules.
public typealias NativeProjectConfigurationProvider = @convention(c) (UnsafeMutablePointer<Int32>) -> UnsafePointer<UInt8>
public typealias NativeProjectValidation = @convention(c) (UnsafePointer<UInt8>, Int32) -> Int32
public typealias NativeProjectTestCount = @convention(c) () -> Int32
public typealias NativeProjectTestName = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> UnsafePointer<UInt8>
public typealias NativeProjectTestRun = @convention(c) (Int32) -> Int32

func acceptsProjectText(_ text: String, validation: NativeProjectValidation) -> Bool {
    let bytes = Array(text.utf8) + [0]
    guard let length = Int32(exactly: bytes.count - 1) else { return false }
    return bytes.withUnsafeBufferPointer { validation($0.baseAddress!, length) != 0 }
}

struct NativeProjectTestCase: Encodable {
    let name: String
    let passed: Bool
}

struct NativeProjectConfiguration: Decodable {
    enum Layout: String, Decodable {
        case form, checklist
    }
    struct Field: Decodable, Identifiable {
        enum Kind: String, Decodable {
            case text, number, toggle, choice
        }

        let id: String
        let label: String
        let placeholder: String
        let kind: Kind?
        let choices: [String]?
        let initialValue: String?

        var control: Kind { kind ?? .text }
        var defaultValue: String {
            if let initialValue { return initialValue }
            switch control {
            case .text, .number: return ""
            case .toggle: return "false"
            case .choice: return choices?.first ?? ""
            }
        }

        var isConfigured: Bool {
            guard !id.isEmpty, !label.isEmpty else { return false }
            if control == .choice {
                guard let choices, !choices.isEmpty, choices.allSatisfy({ !$0.isEmpty }),
                      Set(choices).count == choices.count else { return false }
            }
            if let initialValue { return acceptsValue(initialValue) }
            return true
        }

        func acceptsValue(_ value: String) -> Bool {
            switch control {
            case .text: return true
            case .number:
                let canonical = value.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
                return Double(canonical)?.isFinite == true
            case .toggle: return value == "true" || value == "false"
            case .choice: return choices?.contains(value) == true
            }
        }

        func displayValue(_ value: String) -> String {
            control == .toggle ? (value == "true" ? "On" : "Off") : value
        }
    }

    struct Appearance: Decodable {
        let typeface: String
        let mode: String
        let accent: String
        let sizing: String

        var fontDesign: Font.Design {
            switch typeface {
            case "rounded": .rounded
            case "serif": .serif
            case "monospaced": .monospaced
            default: .default
            }
        }

        var colorScheme: ColorScheme? {
            switch mode {
            case "light": .light
            case "dark": .dark
            default: nil
            }
        }

        var color: Color? {
            guard accent.count == 6, let value = UInt32(accent, radix: 16) else { return nil }
            return Color(red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
        }

        var controlSize: ControlSize {
            switch sizing {
            case "compact": .small
            case "spacious": .large
            default: .regular
            }
        }
    }

    let layout: Layout?
    let listTitle: String?
    let emptyText: String?
    let completionTitle: String?
    let appearance: Appearance?
    let title: String
    let detailTitle: String
    let actionTitle: String
    let fields: [Field]
}

@MainActor
final class NativeProjectDelegate: UIResponder, UIApplicationDelegate {
    static var configuration: NativeProjectConfiguration?
    static var validate: NativeProjectValidation?
    static var tests: (NativeProjectTestCount, NativeProjectTestName, NativeProjectTestRun)?
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        if let configuration = Self.configuration, let validate = Self.validate {
            window.rootViewController = UIHostingController(rootView: NativeProjectRoot(configuration: configuration, validate: validate))
        } else {
            window.rootViewController = UIHostingController(rootView: ContentUnavailableView("Invalid project configuration", systemImage: "exclamationmark.triangle"))
        }
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        guard let configuration = Self.configuration, let tests = Self.tests,
              let input = URLComponents(url: url, resolvingAgainstBaseURL: false),
              input.host == "test", let query = input.queryItems,
              let project = query.first(where: { $0.name == "project" })?.value,
              let nonce = query.first(where: { $0.name == "nonce" })?.value,
              UUID(uuidString: project) != nil, UUID(uuidString: nonce) != nil else { return false }
        let count = tests.0()
        let typedForm = configuration.layout != .checklist && configuration.fields.contains { $0.control != .text }
        let maximumProjectTests: Int32 = configuration.layout == .checklist ? 27 : typedForm ? 28 : 29
        guard (1...maximumProjectTests).contains(count) else { return false }
        var results: [NativeProjectTestCase] = []
        var names = Set<String>()
        for index in 0..<count {
            var length: Int32 = 0
            let bytes = tests.1(index, &length)
            guard (1...200).contains(length),
                  let name = String(data: Data(bytes: bytes, count: Int(length)), encoding: .utf8),
                  names.insert(name).inserted else { return false }
            results.append(NativeProjectTestCase(name: name, passed: tests.2(index) != 0))
        }
        let runtimeTests = Self.runtimeTests(configuration: configuration, validation: Self.validate)
        guard runtimeTests.allSatisfy({ names.insert($0.name).inserted }) else { return false }
        results.append(contentsOf: runtimeTests)
        guard let data = try? JSONEncoder().encode(results) else { return false }
        var output = URLComponents()
        output.scheme = "gitkittie-build"
        output.host = "test-result"
        output.queryItems = [URLQueryItem(name: "project", value: project),
                             URLQueryItem(name: "nonce", value: nonce),
                             URLQueryItem(name: "cases", value: data.base64EncodedString())]
        guard let callback = output.url else { return false }
        app.open(callback)
        return true
    }


    private static func runtimeTests(configuration: NativeProjectConfiguration, validation: NativeProjectValidation?) -> [NativeProjectTestCase] {
        if configuration.layout == .checklist, let validation, let field = configuration.fields.first {
            var items: [NativeChecklistItem] = []
            let added = NativeChecklistRules.add(" First ", to: &items, validation: validation)
                && NativeChecklistRules.add("Second", to: &items, validation: validation)
            let distinct = added && items.count == 2 && items[0].id != items[1].id && items[0].title == "First"
            if let first = items.first { NativeChecklistRules.complete(first.id, value: true, in: &items) }
            let completion = distinct && items[0].completed && !items[1].completed
            let suite = "GitKittieNativeRuntimeTests." + UUID().uuidString
            var persisted = false
            if let store = UserDefaults(suiteName: suite) {
                defer { store.removePersistentDomain(forName: suite) }
                let key = "gitkittie.native-project.checklist." + field.id
                do {
                    store.set(try NativeChecklistRules.encode(items), forKey: key)
                    if let data = UserDefaults(suiteName: suite)?.data(forKey: key) {
                        persisted = try NativeChecklistRules.decode(data) == items
                    }
                } catch {
                    NSLog("Independent checklist persistence test failed: %@", error.localizedDescription)
                }
            }
            return [
                NativeProjectTestCase(name: "Checklist items have distinct identities and trimmed titles", passed: distinct),
                NativeProjectTestCase(name: "Completing one item leaves the other unchanged", passed: completion),
                NativeProjectTestCase(name: "Native runtime reloads checklist order and completion", passed: persisted)
            ]
        }
            let suite = "GitKittieNativeRuntimeTests." + UUID().uuidString
            let storageTestName = "Native runtime reloads saved text"
            var stored = false
            if let store = UserDefaults(suiteName: suite) {
                defer { store.removePersistentDomain(forName: suite) }
                let values = Dictionary(uniqueKeysWithValues: configuration.fields.map { field in
                    let sample: String
                    switch field.control {
                    case .text: sample = "Saved test value"
                    case .number: sample = "42.5"
                    case .toggle: sample = "true"
                    case .choice: sample = field.choices?.first ?? ""
                    }
                    return (field.id, sample)
                })
                do {
                    store.set(try JSONEncoder().encode(values), forKey: "gitkittie.native-project.fields")
                    if let data = UserDefaults(suiteName: suite)?.data(forKey: "gitkittie.native-project.fields") {
                        stored = try JSONDecoder().decode([String: String].self, from: data) == values
                    }
                } catch {
                    NSLog("Independent project persistence test failed: %@", error.localizedDescription)
                }
            }
            var results = [NativeProjectTestCase(name: storageTestName, passed: stored)]
            let typedFields = configuration.fields.filter { $0.control != .text }
            if !typedFields.isEmpty {
                let valid = typedFields.allSatisfy { field in
                    switch field.control {
                    case .text: return true
                    case .number: return field.acceptsValue("42.5") && !field.acceptsValue("not a number")
                    case .toggle: return field.acceptsValue("true") && field.acceptsValue("false") && !field.acceptsValue("maybe")
                    case .choice: return field.choices?.allSatisfy(field.acceptsValue) == true && !field.acceptsValue("")
                    }
                }
                results.append(NativeProjectTestCase(name: "Native form validates number, switch and choice values", passed: valid))
            }
            return results
    }

}

private struct NativeProjectRoot: View {
    let configuration: NativeProjectConfiguration
    let validate: NativeProjectValidation

    var body: some View {
        Group {
            if configuration.layout == .checklist, let field = configuration.fields.first {
                NativeChecklistView(configuration: configuration, field: field, validate: validate)
            } else {
                NativeProjectView(configuration: configuration, validate: validate)
            }
        }
        .fontDesign(configuration.appearance?.fontDesign ?? .default)
        .preferredColorScheme(configuration.appearance?.colorScheme)
        .tint(configuration.appearance?.color)
        .controlSize(configuration.appearance?.controlSize ?? .regular)
    }
}

private struct NativeProjectView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let configuration: NativeProjectConfiguration
    let validate: NativeProjectValidation
    @AppStorage("gitkittie.native-project.fields") private var stored = Data()

    @State private var storageError: String?

    private var values: [String: String]? {
        if stored.isEmpty { return [:] }
        return try? JSONDecoder().decode([String: String].self, from: stored)
    }

    private func binding(for field: NativeProjectConfiguration.Field) -> Binding<String> {
        Binding(get: { values?[field.id] ?? field.defaultValue }, set: { value in
            guard var updated = values else {
                storageError = "Saved text could not be read."
                return
            }
            updated[field.id] = value
            do {
                stored = try JSONEncoder().encode(updated)
                storageError = nil
            } catch {
                storageError = error.localizedDescription
            }
        })
    }

    private var canOpen: Bool {
        guard let values else { return false }
        return configuration.fields.allSatisfy { field in
            let value = values[field.id, default: field.defaultValue]
            return field.acceptsValue(value) && acceptsProjectText(value, validation: validate)
        }
    }

    @ViewBuilder
    private func fieldControl(_ field: NativeProjectConfiguration.Field) -> some View {
        let value = binding(for: field)
        switch field.control {
        case .text:
            TextField(field.placeholder, text: value, axis: .vertical)
                .lineLimit(3...12)
                .accessibilityLabel(field.label)
        case .number:
            TextField(field.placeholder, text: value)
                .keyboardType(.decimalPad)
                .accessibilityLabel(field.label)
        case .toggle:
            Toggle(field.label, isOn: Binding(get: { value.wrappedValue == "true" }, set: { value.wrappedValue = $0 ? "true" : "false" }))
        case .choice:
            Picker(field.label, selection: value) {
                if let choices = field.choices {
                    if !choices.contains(value.wrappedValue) {
                        Text(value.wrappedValue).tag(value.wrappedValue)
                    }
                    ForEach(choices, id: \.self) { choice in Text(choice).tag(choice) }
                }
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if values == nil {
                    Text("Saved text could not be read. Restore a compatible project version to continue.")
                        .foregroundStyle(.red)
                }
                if let storageError { Text(storageError).foregroundStyle(.red) }
                ForEach(configuration.fields) { field in
                    Section(field.label) {
                        fieldControl(field)
                            .disabled(values == nil)
                    }
                }
                NavigationLink(configuration.actionTitle) {
                    List(configuration.fields) { field in
                        Section(field.label) {
                            Text(field.displayValue(values?[field.id] ?? field.defaultValue))
                        }
                    }
                    .navigationTitle(configuration.detailTitle)
                }
                .disabled(!canOpen)
            }
            .navigationTitle(configuration.title)
            .navigationBarTitleDisplayMode(dynamicTypeSize.isAccessibilitySize ? .inline : .large)
        }
    }
}

@_cdecl("gk_project_run")
public func nativeProjectRun(_ provider: NativeProjectConfigurationProvider, _ validation: NativeProjectValidation,
                             _ testCount: NativeProjectTestCount, _ testName: NativeProjectTestName,
                             _ testRun: NativeProjectTestRun) -> Int32 {
    MainActor.assumeIsolated {
        var size: Int32 = 0
        let bytes = provider(&size)
        if size > 0 && size <= 1_000_000,
           let configuration = try? JSONDecoder().decode(NativeProjectConfiguration.self, from: Data(bytes: bytes, count: Int(size))),
           !configuration.fields.isEmpty,
           (configuration.layout != .checklist || (configuration.fields.count == 1 && configuration.fields[0].control == .text)),
           configuration.fields.allSatisfy(\.isConfigured),
           Set(configuration.fields.map(\.id)).count == configuration.fields.count {
            NativeProjectDelegate.configuration = configuration
            NativeProjectDelegate.validate = validation
            NativeProjectDelegate.tests = (testCount, testName, testRun)
        }
        return UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(NativeProjectDelegate.self))
    }
}

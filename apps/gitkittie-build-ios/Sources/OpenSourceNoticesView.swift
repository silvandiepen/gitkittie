import SwiftUI

struct OpenSourceNoticesView: View {
    private struct Notice: Identifiable {
        let name: String
        let paths: [String]
        var id: String { name }
    }

    private let notices = [
        Notice(name: "a-Shell", paths: ["a-Shell-LICENSE.txt"]),
        Notice(name: "Codex", paths: ["Codex-LICENSE.txt"]),
        Notice(name: "Clang", paths: ["clang-LICENSE.txt"]),
        Notice(name: "Dash", paths: ["Dash-COPYING.txt"]),
        Notice(name: "ios_system", paths: ["ios_system-LICENSE.txt"]),
        Notice(name: "Text command utilities", paths: ["ios-system-text-NOTICES.txt"]),
        Notice(name: "Shell command utilities", paths: ["ios-system-shell-NOTICES.txt"]),
        Notice(name: "File command utilities", paths: ["ios-system-files-NOTICES.txt"]),
        Notice(name: "LibYAML", paths: ["libyaml-LICENSE.txt"]),
        Notice(name: "LLVM", paths: ["llvm-LICENSE.txt"]),
        Notice(name: "LLD", paths: ["lld-LICENSE.txt"]),
        Notice(name: "ripgrep", paths: ["ripgrep-LICENSE-MIT.txt", "ripgrep-UNLICENSE.txt"]),
        Notice(name: "Swift", paths: ["IndependentSwiftResources/LICENSE-Swift.txt"]),
        Notice(name: "SwiftTerm", paths: ["SwiftTerm-LICENSE.txt"]),
        Notice(name: "XTool", paths: ["XTool-LICENSE.txt"]),
        Notice(name: "Yams", paths: ["Yams-LICENSE.txt"]),
        Notice(name: "ZIPFoundation", paths: ["ZIPFoundation-LICENSE.txt"])
    ]

    var body: some View {
        List {
            Section("Bundled components") {
                ForEach(notices) { notice in
                    NavigationLink(notice.name) { detail(notice) }
                    if notice.name == "Codex" {
                        NavigationLink("Codex Dependency Notices") { CodexDependencyNoticesView() }
                    }
                }
            }
            .themedRows()
            #if BARISTORE_RUNTIME
            Section("Development signing components") {
                NavigationLink("BariStore") {
                    detail(Notice(name: "BariStore", paths: ["SigningRuntime/BariStore-LICENSE", "SigningRuntime/BariStore-THIRD-PARTY-NOTICES.md"]))
                }
                NavigationLink("LocalDevVPN") {
                    detail(Notice(name: "LocalDevVPN", paths: ["SigningRuntime/LocalDevVPN-LICENSE"]))
                }
            }
            .themedRows()
            #endif
        }
        .themedList()
        .navigationTitle("Open Source Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detail(_ notice: Notice) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(notice.paths, id: \.self) { path in
                    if let url = Bundle.main.resourceURL?.appending(path: path),
                       let text = try? String(contentsOf: url, encoding: .utf8) {
                        Text(text).textSelection(.enabled)
                    } else {
                        Text("License text could not be loaded.").foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Theme.window)
        .navigationTitle(notice.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CodexDependencyNoticesView: View {
    private struct Index: Decodable {
        let components: [Component]
    }

    private struct Component: Decodable, Identifiable {
        struct Notice: Decodable, Identifiable {
            let name: String
            let path: String
            let source: URL?
            var id: String { name + path }
        }
        let name: String
        let version: String
        let license: String?
        let source: URL?
        let revision: String?
        let repository: URL?
        let notices: [Notice]
        let sourceDeclarations: [Notice]?
        var id: String { name + "@" + version }
    }

    @State private var components: [Component] = []
    @State private var query = ""
    @State private var loadError = false

    private var directory: URL? { Bundle.main.resourceURL?.appending(path: "CodexDependencyNotices") }

    private var filtered: [Component] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return components }
        return components.filter { $0.name.localizedCaseInsensitiveContains(query) || ($0.license?.localizedCaseInsensitiveContains(query) ?? false) }
    }

    var body: some View {
        List {
            if loadError {
                Text("Dependency notices could not be loaded.").foregroundStyle(.secondary)
            } else {
                ForEach(filtered) { component in
                    NavigationLink {
                        detail(component)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(component.name) \(component.version)")
                            if let license = component.license { Text(license).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        }
        .themedList()
        .searchable(text: $query, prompt: "Find a dependency")
        .navigationTitle("Codex Dependencies")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard components.isEmpty, let directory else { return }
            do {
                components = try JSONDecoder().decode(Index.self, from: Data(contentsOf: directory.appending(path: "index.json"))).components
            } catch { loadError = true }
        }
    }

    private func detail(_ component: Component) -> some View {
        List {
            Section("Component") {
                LabeledContent("Version", value: component.version)
                if let license = component.license { LabeledContent("License", value: license) }
                if let source = component.source, source.scheme == "https" { Link("Source package", destination: source) }
                if let revision = component.revision, let repository = component.repository, repository.scheme == "https", repository.host == "github.com" {
                    let base = repository.absoluteString.hasSuffix(".git") ? String(repository.absoluteString.dropLast(4)) : repository.absoluteString
                    if let link = URL(string: base + "/tree/" + revision) {
                        Link("Source revision " + String(revision.prefix(12)), destination: link)
                    }
                }
            }
            if component.notices.isEmpty {
                Section("License references") {
                    Text("This source package did not include a separate license text. The source declarations are included below.").foregroundStyle(.secondary)
                    if component.license?.contains("MIT") == true { Link("MIT license reference", destination: URL(string: "https://spdx.org/licenses/MIT.html")!) }
                    if component.license?.contains("Apache-2.0") == true { Link("Apache 2.0 license reference", destination: URL(string: "https://www.apache.org/licenses/LICENSE-2.0")!) }
                }
            }
            ForEach(component.notices + (component.sourceDeclarations ?? [])) { notice in
                Section(notice.name) {
                    if let directory, let data = try? Data(contentsOf: directory.appending(path: notice.path)) {
                        Text(String(decoding: data, as: UTF8.self)).textSelection(.enabled)
                        if let source = notice.source, source.scheme == "https" { Link("Upstream notice", destination: source) }
                    } else {
                        Text("License text could not be loaded.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .themedList()
        .navigationTitle(component.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

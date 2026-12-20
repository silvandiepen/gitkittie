import SwiftUI

struct ProjectSwiftFile: Identifiable, Hashable {
    let path: String
    let contents: String
    let priorContents: String?
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

struct ProjectFilesView: View {
    let load: () throws -> [ProjectSwiftFile]
    let busy: Bool
    @State private var files: [ProjectSwiftFile] = []
    @State private var sourceError: String?
    let save: (String, String) -> Bool
    let export: () throws -> URL
    @State private var archive: URL?
    @State private var error: String?

    var body: some View {
        List {
            Group {
                Section("Swift Source Files") {
                    if let sourceError {
                        Text("Could not load Swift files. \(sourceError)").foregroundStyle(.secondary)
                        Button("Retry Loading Files", systemImage: "arrow.clockwise", action: reload)
                    } else if files.isEmpty {
                        Text("No Swift files are available for this project.").foregroundStyle(.secondary)
                    }
                    ForEach(files) { file in
                        NavigationLink {
                            ProjectSwiftEditor(file: file, busy: busy) { path, contents in
                                guard save(path, contents) else { return false }
                                reload()
                                archive = nil
                                return true
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(file.name, systemImage: "swift")
                                Text(file.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if let previous = file.priorContents {
                                    Text(previous.isEmpty ? "New source file" : "Changes available")
                                        .font(.caption).foregroundStyle(Theme.accentText)
                                }
                            }
                        }
                    }
                }
                Section("Export") {
                    Button("Prepare Source and Project ZIP", systemImage: "archivebox") {
                        do { archive = try export(); error = nil }
                        catch { self.error = error.localizedDescription }
                    }.disabled(busy || files.isEmpty)
                    if let archive {
                        ShareLink(item: archive) { Label("Share Project ZIP", systemImage: "square.and.arrow.up") }
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                }
            }.themedRows()
        }
        .themedList()
        .navigationTitle("Project Files")
        .onAppear(perform: reload)
    }

    private func reload() {
        do {
            files = try load()
            sourceError = nil
        } catch {
            sourceError = error.localizedDescription
        }
    }
}

private struct ProjectSwiftEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let file: ProjectSwiftFile
    let busy: Bool
    let save: (String, String) -> Bool
    @State private var contents: String
    private enum Version: String, CaseIterable { case current = "Current", changes = "Changes", previous = "Previous" }
    @State private var version = Version.current
    @State private var error: String?
    @State private var asksDiscard = false

    init(file: ProjectSwiftFile, busy: Bool, save: @escaping (String, String) -> Bool) {
        self.file = file
        self.busy = busy
        self.save = save
        _contents = State(initialValue: file.contents)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(file.name)
                .font(.subheadline.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .accessibilityLabel("Source file: \(file.name)")
            if file.priorContents != nil {
                if dynamicTypeSize.isAccessibilitySize {
                    versionPicker.pickerStyle(.menu).padding()
                } else {
                    versionPicker.pickerStyle(.segmented).padding()
                }
            }
            if version == .changes, let prior = file.priorContents {
                ProjectSourceDiffView(previous: prior, current: contents)
            } else if version == .previous, let prior = file.priorContents {
                ScrollView {
                    if prior.isEmpty {
                        Text("This file had no source in the previous snapshot.").foregroundStyle(.secondary).padding()
                    } else {
                        Text(prior).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                }
                if !prior.isEmpty {
                    Button("Restore Previous Source", systemImage: "arrow.uturn.backward") {
                        contents = prior
                        version = .current
                    }.buttonStyle(.bordered).padding().disabled(busy)
                }
            } else {
                TextEditor(text: $contents)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .scrollContentBackground(.hidden).padding(8)
                    .disabled(busy)
                    .accessibilityLabel("Swift source code")
            }
            if let error { Text(error).font(.footnote).padding().foregroundStyle(.red) }
        }
        .background(Theme.window.ignoresSafeArea())
        .navigationTitle("Swift Source")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(contents != file.contents)
        .toolbar {
            if contents != file.contents {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { asksDiscard = true } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard save(file.path, contents) else { error = "The Swift file could not be saved."; return }
                    dismiss()
                }.disabled(busy || contents == file.contents || contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .confirmationDialog("Discard your unsaved changes?", isPresented: $asksDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
        }
    }

    private var versionPicker: some View {
        Picker("Version", selection: $version) {
            ForEach(Version.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }
}


private struct ProjectSourceDiffView: View {
    let previous: String
    let current: String
    @State private var diff: ProjectSourceDiff?
    @State private var calculating = true
    @ScaledMetric(relativeTo: .footnote) private var lineNumberWidth = 44.0
    @ScaledMetric(relativeTo: .footnote) private var markerWidth = 16.0

    var body: some View {
        Group {
            if calculating {
                ProgressView("Comparing source…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let diff {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(diff.lines) { line in
                            HStack(alignment: .top, spacing: 8) {
                                Text(line.oldNumber.map(String.init) ?? " ").frame(width: lineNumberWidth, alignment: .trailing)
                                Text(line.newNumber.map(String.init) ?? " ").frame(width: lineNumberWidth, alignment: .trailing)
                                Text(line.change == .added ? "+" : line.change == .removed ? "−" : " ").frame(width: markerWidth)
                                Text(line.text.isEmpty ? " " : line.text).fixedSize(horizontal: true, vertical: false)
                            }
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(Color.primary)
                            .padding(.vertical, 3)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.change == .unchanged ? Color.clear : (line.change == .added ? Color.green : Color.red).opacity(0.1))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(line.change.rawValue) line \(line.newNumber ?? line.oldNumber ?? 0). \(line.text)")
                        }
                    }.textSelection(.enabled)
                }
            } else {
                ContentUnavailableView("Inline Comparison Unavailable", systemImage: "doc.text.magnifyingglass", description: Text("Open Current or Previous to review the full source."))
            }
        }
        .task(id: current) {
            calculating = true
            let previous = previous
            let current = current
            let comparison = await Task.detached { ProjectSourceDiff(previous: previous, current: current) }.value
            guard !Task.isCancelled else { return }
            diff = comparison
            calculating = false
        }
    }
}

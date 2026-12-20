import SwiftUI

struct NativeChecklistItem: Identifiable, Codable, Equatable {
    var id = UUID()
    let title: String
    var completed = false
}

enum NativeChecklistRules {
    static func decode(_ data: Data) throws -> [NativeChecklistItem] {
        guard !data.isEmpty else { return [] }
        return try JSONDecoder().decode([NativeChecklistItem].self, from: data)
    }

    static func encode(_ items: [NativeChecklistItem]) throws -> Data {
        try JSONEncoder().encode(items)
    }

    @discardableResult
    static func add(_ title: String, to items: inout [NativeChecklistItem], validation: NativeProjectValidation) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, acceptsProjectText(title, validation: validation) else { return false }
        items.append(NativeChecklistItem(title: title))
        return true
    }

    static func complete(_ id: UUID, value: Bool, in items: inout [NativeChecklistItem]) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].completed = value
    }
}

struct NativeChecklistView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let configuration: NativeProjectConfiguration
    let validate: NativeProjectValidation
    private let field: NativeProjectConfiguration.Field
    @AppStorage private var stored: Data
    @State private var title = ""
    @State private var storageError: String?

    init(configuration: NativeProjectConfiguration, field: NativeProjectConfiguration.Field, validate: NativeProjectValidation) {
        self.configuration = configuration
        self.field = field
        self.validate = validate
        _stored = AppStorage(wrappedValue: Data(), "gitkittie.native-project.checklist." + field.id)
    }

    private var items: [NativeChecklistItem]? {
        try? NativeChecklistRules.decode(stored)
    }

    private func save(_ items: [NativeChecklistItem]) {
        do {
            stored = try NativeChecklistRules.encode(items)
            storageError = nil
        } catch {
            storageError = error.localizedDescription
        }
    }

    private var canAdd: Bool {
        items != nil && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            acceptsProjectText(title.trimmingCharacters(in: .whitespacesAndNewlines), validation: validate)
    }

    private func addItem() {
        guard var updated = items, NativeChecklistRules.add(title, to: &updated, validation: validate) else { return }
        save(updated)
        if storageError == nil { title = "" }
    }

    private func completion(_ id: UUID) -> Binding<Bool> {
        Binding(get: { items?.first(where: { $0.id == id })?.completed ?? false }, set: { value in
            guard var updated = items else { return }
            NativeChecklistRules.complete(id, value: value, in: &updated)
            save(updated)
        })
    }

    var body: some View {
        NavigationStack {
            List {
                Section(field.label) {
                    TextField(field.placeholder, text: $title)
                        .accessibilityLabel(field.placeholder)
                        .onSubmit(addItem)
                        .disabled(items == nil)
                    Button(configuration.actionTitle, systemImage: "plus", action: addItem)
                        .disabled(!canAdd)
                }
                Section(configuration.listTitle ?? "Checklist") {
                    if let items {
                        if items.isEmpty {
                            Text(configuration.emptyText ?? "Add your first item to get started.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(items) { item in
                            NavigationLink {
                                Form {
                                    Text(item.title)
                                    Toggle(configuration.completionTitle ?? "Completed", isOn: completion(item.id))
                                        .disabled(self.items == nil)
                                    if let storageError { Text(storageError).foregroundStyle(.red) }
                                }
                                .navigationTitle(configuration.detailTitle)
                            } label: {
                                Label(item.title, systemImage: item.completed ? "checkmark.circle.fill" : "circle")
                                    .accessibilityValue(item.completed ? (configuration.completionTitle ?? "Completed") : "Incomplete")
                            }
                        }
                    } else {
                        Text("Saved items could not be read. Restore a compatible project version to continue.")
                            .foregroundStyle(.red)
                    }
                    if let storageError { Text(storageError).foregroundStyle(.red) }
                }
            }
            .navigationTitle(configuration.title)
            .navigationBarTitleDisplayMode(dynamicTypeSize.isAccessibilitySize ? .inline : .large)
        }
    }
}

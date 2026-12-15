import GitKanbanKit
import GitKittieKit
import SwiftUI

/// A suggested ticket from Quick Create, open in full to read and change before it is
/// created (GITKITTIE-154). Save puts the edit back in the suggestions; nothing is written
/// to the board here.
struct GeneratedTicketEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let original: AIGeneratedTicket
    @State private var draft: AIGeneratedTicket

    init(ticket: AIGeneratedTicket) {
        original = ticket
        _draft = State(initialValue: ticket)
    }

    private var priorities: [Priority] { model.board?.config.priorities ?? [] }
    private var types: [String] { model.board?.config.types ?? [] }
    private var epics: [Epic] { model.board?.config.epics ?? [] }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title", text: $draft.title, axis: .vertical)
                        .accessibilityIdentifier("suggestedTicketTitle")
                }
                Section("Description") {
                    WritingTools(text: $draft.description, identifier: "generatedTaskDescription")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    TextEditor(text: $draft.description)
                        .frame(minHeight: 200)
                        .accessibilityIdentifier("suggestedTicketDescription")
                }
                Section {
                    if !priorities.isEmpty {
                        Picker("Priority", selection: Binding(get: { draft.priority ?? "" }, set: { draft.priority = $0.isEmpty ? nil : $0 })) {
                            Text("None").tag("")
                            ForEach(priorities, id: \.id) { Text($0.name ?? $0.id).tag($0.id) }
                        }
                    }
                    if !types.isEmpty {
                        Picker("Type", selection: Binding(get: { draft.type ?? "" }, set: { draft.type = $0.isEmpty ? nil : $0 })) {
                            Text("None").tag("")
                            ForEach(types, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    if !epics.isEmpty {
                        Picker("Epic", selection: Binding(get: { draft.epic ?? "" }, set: { draft.epic = $0.isEmpty ? nil : $0 })) {
                            Text("None").tag("")
                            ForEach(epics, id: \.id) { Text($0.name ?? $0.id).tag($0.id) }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Suggested Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.updateGeneratedTicket(original, to: draft)
                        dismiss()
                    }
                    .accessibilityIdentifier("saveSuggestedTicket")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 480)
        #endif
    }
}

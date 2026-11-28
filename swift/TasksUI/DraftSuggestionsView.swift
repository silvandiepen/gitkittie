import GitKanbanKit
import GitKittieKit
import SwiftUI

/// What a model suggests for the task being written, each with Accept and Reject
/// (GITKITTIE-152). Nothing is written into the task until Accept; the section is the
/// same on the iPhone and the Mac. It is a form section: put it in the new-task form.
struct DraftSuggestionsSection: View {
    let suggestions: [DraftSuggestion]
    let accept: (DraftSuggestion) -> Void
    let reject: (DraftSuggestion) -> Void

    private func heading(_ kind: DraftSuggestion.Kind) -> String {
        switch kind {
        case .title: return "Title"
        case .description: return "Description"
        case .priority: return "Priority"
        case .type: return "Type"
        case .splitTask: return "Separate task"
        }
    }

    private func acceptLabel(_ kind: DraftSuggestion.Kind) -> String {
        switch kind {
        case .description: return "Add to description"
        case .splitTask: return "Create task"
        default: return "Use"
        }
    }

    var body: some View {
        if !suggestions.isEmpty {
            Section {
                ForEach(suggestions) { suggestion in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(heading(suggestion.kind)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(suggestion.value)
                            .font(suggestion.kind == .description ? .callout : .body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let detail = suggestion.ticket?.description, !detail.isEmpty {
                            Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                        }
                        HStack(spacing: 10) {
                            Button(acceptLabel(suggestion.kind)) { accept(suggestion) }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("acceptSuggestion")
                            Button("Reject") { reject(suggestion) }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("rejectSuggestion")
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Suggested \(heading(suggestion.kind)): \(suggestion.value)")
                }
            } header: {
                Text("Suggestions")
            } footer: {
                Text("Nothing is written to the task until you accept it.")
            }
        }
    }
}

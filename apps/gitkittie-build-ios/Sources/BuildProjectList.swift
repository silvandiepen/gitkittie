import SwiftUI

struct BuildProjectList: View {
    @Environment(\.dismiss) private var dismiss
    let workflow: ProjectWorkflow
    let disabled: Bool
    let select: (UUID) -> Void
    let create: () -> Void

    var body: some View {
        List {
            Group {
                ForEach(workflow.projects) { project in
                    Button {
                        select(project.id)
                        dismiss()
                    } label: {
                        HStack {
                            Text(project.title)
                            Spacer()
                            if workflow.currentID == project.id {
                                Image(systemName: "checkmark")
                                    .accessibilityLabel("Current project")
                            }
                        }
                    }
                    .disabled(disabled)
                }
            }.themedRows()
        }
        .themedList()
        .navigationTitle("Projects")
        .toolbar {
            Button("New App", systemImage: "plus", action: create).disabled(disabled)
        }
    }
}

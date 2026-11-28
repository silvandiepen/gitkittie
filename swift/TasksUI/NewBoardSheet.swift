import GitKanbanKit
import SwiftUI

public struct NewBoardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var repositoryName = "tasks"
    @State private var boardName = "My Tasks"
    @State private var namespace = ""
    @State private var laneStyle: BoardLaneStyle = .simple

    public init() {}

    public var body: some View {
        NavigationStack {
            Form {
                Section("Repository") {
                    TextField("Name", text: $repositoryName)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    if !model.organizations.isEmpty {
                        Picker("Owner", selection: $namespace) {
                            Text("Personal account · \(model.connection?.login ?? "")").tag("")
                            ForEach(model.organizations) { organization in
                                Text(organization.name.map { "\($0) · @\(organization.login)" } ?? "@\(organization.login)")
                                    .tag(organization.login)
                            }
                        }
                    }
                    Text("Only you and people you invite can see this private repository.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("First board") {
                    TextField("Board name", text: $boardName)
                    Picker("Lanes", selection: $laneStyle) {
                        Text("Simple · To do, Doing, Done").tag(BoardLaneStyle.simple)
                        Text("Agent workflow · To do, In Progress, In Review, Testing, Done").tag(BoardLaneStyle.agent)
                    }
                }

                if let progress = model.boardCreationProgress {
                    Section { HStack { ProgressView(); Text(progress) } }
                } else if let error = model.errorMessage {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("New Board")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(model.boardCreationProgress != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create Board") {
                        Task { await model.createBoardRepository(repositoryName: repositoryName, namespace: namespace.isEmpty ? nil : namespace, boardName: boardName, laneStyle: laneStyle) }
                    }
                    .disabled(model.boardCreationProgress != nil || repositoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || boardName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .task { await model.loadOrganizations() }
            .onChange(of: model.activeRepo?.id) { _, repoID in
                if repoID != nil && model.pendingBoardSetup == nil { dismiss() }
            }
        }
    }
}

import SwiftUI

struct BuildAgentSettings: View {
    let workflow: ProjectWorkflow
    let git: RepositoryVersions
    let building: Bool
    let saveCheckpoint: () -> Void
    @State private var showsBoardSettings = false
    @State private var proposedRepository: String?
    @State private var asksToEnableBackup = false

    var body: some View {
        Form {
            Group {
                Section {
                    Toggle("Automatic Git Backups", isOn: automaticBackups)
                        .disabled((workflow.linkedRepository == nil && workflow.backupRepository == nil) || git.backingUp || building)
                    if let destination = workflow.backupRepository {
                        LabeledContent("Repository", value: destination)
                        LabeledContent("Backup branch", value: workflow.branch)
                            .font(.footnote)
                        if workflow.currentID != nil {
                            Button("Back Up Latest Checkpoint") {
                                saveCheckpoint()
                            }
                            .disabled(git.backingUp || building)
                        }
                    }
                    if let status = git.backupStatus { Text(status).font(.footnote) }
                    if workflow.linkedRepository == nil {
                        Text("Connect GitHub and select a repository to enable backups.")
                            .font(.footnote)
                    }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("Successful builds save a local checkpoint. With automatic backups enabled, GitKittie Build commits the generated source and project notes to its own branch in the selected repository.")
                }

                Section("App Repository") {
                    NavigationLink {
                        Form {
                            Group {
                                RepositoryVersionsSection(model: git, onRepositoryChanged: { repository in
                                    workflow.linkRepository(repository)
                                })
                            }.themedRows()
                        }
                        .themedList()
                        .navigationTitle("App Repository")
                    } label: {
                        LabeledContent("GitHub", value: workflow.linkedRepository ?? "Local project")
                    }
                    .disabled(git.backingUp || building || workflow.currentID == nil)
                }
                Section("Project Board") {
                    LabeledContent("Tickets", value: workflow.boardDestination?.repository ?? "App repository")
                    if let destination = workflow.boardDestination {
                        LabeledContent("Board folder", value: destination.root.isEmpty ? "Repository root" : destination.root)
                    }
                    Button("Change Board Destination") { showsBoardSettings = true }
                        .disabled(git.backingUp || building || workflow.currentID == nil)
                    if workflow.boardDestination != nil {
                        Button("Back Up Project Board", action: saveCheckpoint)
                            .disabled(git.backingUp || building)
                    }
                    Text("Project docs are backed up to the app repository.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Codex") {
                    NavigationLink("Agent Library") { BuildAgentLibraryView() }
                }
                Section("Local Checkpoints") {
                    if workflow.checkpoints.isEmpty {
                        Text("Your first successful build creates a checkpoint.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(workflow.checkpoints) { checkpoint in
                        VStack(alignment: .leading) {
                            Text(checkpoint.title)
                            Text(checkpoint.date, format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                if let error = workflow.error {
                    Section { Text(error).font(.footnote).foregroundStyle(.secondary) }
                }
            }.themedRows()
        }
        .themedList()
        .navigationTitle("Agent Settings")
        .sheet(isPresented: $showsBoardSettings) {
            BoardDestinationEditor(workflow: workflow, git: git, saveCheckpoint: saveCheckpoint)
        }
        .confirmationDialog("Enable automatic Git backups?", isPresented: $asksToEnableBackup, titleVisibility: .visible) {
            Button("Enable Backups") {
                if let proposedRepository { workflow.setBackupRepository(proposedRepository) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Successful builds will send generated source and project notes to a separate branch in \(proposedRepository ?? "the selected repository").")
        }
    }

    private var automaticBackups: Binding<Bool> {
        Binding(get: { workflow.backupRepository != nil }, set: {
            if $0 {
                proposedRepository = workflow.linkedRepository
                asksToEnableBackup = true
            } else {
                workflow.setBackupRepository(nil)
            }
        })
    }
}

private struct BoardDestinationEditor: View {
    @Environment(\.dismiss) private var dismiss
    let workflow: ProjectWorkflow
    let git: RepositoryVersions
    let saveCheckpoint: () -> Void
    @State private var repository = ""
    @State private var root = ""
    @State private var confirmsSharedBoard = false

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Picker("Tickets Repository", selection: $repository) {
                        Text("App repository (default)").tag("")
                        ForEach(git.repos) { Text($0.fullName).tag($0.id) }
                    }
                    if !repository.isEmpty {
                        TextField("Board folder (optional)", text: $root)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Text("Leave the folder blank to use the repository root. Tickets are committed to the default branch in a folder for this project.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if git.repos.isEmpty {
                        Text("Connect GitHub in Accounts to pick a separate repository.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.themedRows()
            }
            .themedList()
            .navigationTitle("Board Destination")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if repository.isEmpty {
                            workflow.setBoardDestination(nil)
                            dismiss()
                            saveCheckpoint()
                        } else {
                            confirmsSharedBoard = true
                        }
                    }
                    .disabled(!repository.isEmpty && ((!cleanRoot.isEmpty && !ProjectBoardFiles.validRoot(cleanRoot)) ||
                                                      !git.repos.contains { $0.id == repository }))
                }
            }
            .confirmationDialog("Send tickets to this repository?", isPresented: $confirmsSharedBoard,
                                titleVisibility: .visible) {
                Button("Enable Shared Board") {
                    workflow.setBoardDestination(ProjectBoardDestination(repository: repository, root: cleanRoot))
                    dismiss()
                    saveCheckpoint()
                }
            } message: {
                Text("Existing and future tickets, including captured feedback, will be backed up to this repository.")
            }
            .onAppear {
                if let destination = workflow.boardDestination {
                    repository = destination.repository
                    root = destination.root
                }
            }
        }
    }

    private var cleanRoot: String { root.trimmingCharacters(in: .whitespacesAndNewlines) }
}

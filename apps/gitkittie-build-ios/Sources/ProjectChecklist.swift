import SwiftUI

struct ProjectChecklist: View {
    let workflow: ProjectWorkflow
    var save: () -> Void = {}
    var draftRelease: ((StoreListingDraft, @escaping (StoreListingDraft?) -> Void) -> Void)? = nil
    @State private var changed = false

    var body: some View {
        Form {
            Group {
                Section("Project Checklist") {
                    ForEach(ProjectStage.allCases.filter { $0 != .release }) { stage in stageRow(stage) }
                }
                Section {
                    stageRow(.release)
                } header: {
                    Text("Optional Publishing")
                } footer: {
                    Text("Private testing is separate from App Store submission. Publishing setup is optional.")
                }
                if let error = workflow.error {
                    Section { Text(error).font(.footnote).foregroundStyle(.secondary) }
                }
            }.themedRows()
        }
        .themedList()
        .navigationTitle("Project Plan")

    }

    private var releaseBrief: String {
        let title = workflow.title ?? "GitKittie Build project"
        let checks = ProjectStage.release.prompts.enumerated().map { index, text in
            let checked = workflow.checked(index, in: .release) ? "x" : " "
            return "- [\(checked)] \(text)"
        }
        return (["# \(title) release", ""] + checks + ["", workflow.notes(for: .release)]).joined(separator: "\n")
    }

    private func check(_ stage: ProjectStage, index: Int) -> some View {
        Toggle(stage.prompts[index], isOn: Binding(
            get: { workflow.checked(index, in: stage) },
            set: { workflow.setChecked($0, offset: index, stage: stage); changed = true }
        ))
    }

    private func stageRow(_ stage: ProjectStage) -> some View {
        NavigationLink {
            Form {
                Group {
                    Section("With Codex") {
                        ForEach(stage.agentSteps, id: \.self) { check(stage, index: $0) }
                    }
                    Section("Your Review") {
                        ForEach(stage.prompts.indices.filter { !stage.agentSteps.contains($0) }, id: \.self) {
                            check(stage, index: $0)
                        }
                    }
                    if stage == .release {
                        AppleReleaseAccess()
                        Section {
                            if let projectID = workflow.currentID, let title = workflow.title {
                                NavigationLink {
                                    StoreReleaseView(package: StoreReleasePackage(projectID: projectID, title: title), draftWithCodex: draftRelease)
                                } label: {
                                    Label("Prepare App Store Materials", systemImage: "shippingbox")
                                }
                            }
                            ShareLink(item: releaseBrief) {
                                Label("Share Release Checklist and Notes", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                    Section("Notes") {
                        TextField("Decisions, feedback, or next actions", text: Binding(
                            get: { workflow.notes(for: stage) },
                            set: { workflow.setNotes($0, for: stage); changed = true }
                        ), axis: .vertical)
                        .lineLimit(4...12)
                    }
                    if let error = workflow.error {
                        Section { Text(error).font(.footnote).foregroundStyle(.secondary) }
                    }
                }.themedRows()
            }
            .themedList()
            .navigationTitle(stage.title)
            .onDisappear {
                if changed {
                    save()
                    changed = false
                }
            }
        } label: {
            LabeledContent {
                Text("\(workflow.count(stage))/\(stage.prompts.count)")
                    .monospacedDigit()
                    .accessibilityLabel("\(workflow.count(stage)) of \(stage.prompts.count) complete")
            } label: {
                Label(stage.title, systemImage: stage.symbol)
            }
        }
    }
}

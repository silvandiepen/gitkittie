import GitKanbanKit
import SwiftUI

/// Where this repository keeps its pictures: in git (compressed), or in the GitKittie media
/// service with only a small pointer file left in the repository.
struct PictureStorageSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var status: MediaStoreStatus?
    @State private var failure: String?
    @State private var isLoading = true
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    if isLoading {
                        ProgressView()
                    } else if let status, status.usesStore {
                        Section {
                            Label("Pictures are stored outside the repository", systemImage: "photo.on.rectangle")
                            if let service = status.service { LabeledContent("Service", value: service) }
                            if let usage = status.usage {
                                LabeledContent("In the store", value: "\(usage.objects) \(usage.objects == 1 ? "picture" : "pictures"), "
                                    + ByteCountFormatter.string(fromByteCount: Int64(usage.bytes), countStyle: .file))
                            }
                        } footer: {
                            Text("The repository keeps a small reference to each picture.")
                        }
                    } else if let repo = model.activeRepo, model.canUseMediaStore(repo) {
                        Section {
                            Label("Pictures are stored in the repository", systemImage: "photo.on.rectangle")
                        } footer: {
                            Text("Screenshots and photos are compressed before they are saved, as files in the repository's history.")
                        }
                        Section {
                            Button("Store Pictures Outside the Repository") { turnOn(repo) }
                                .disabled(isWorking)
                        } footer: {
                            Text("New pictures then live in the GitKittie media service and the repository keeps a reference to each. Anyone who can read the repository can read its pictures, because the reference includes the key to the store. Older versions of the apps will not show them. Pictures already in the repository stay where they are.")
                        }
                    } else {
                        Section {
                            Text("Picture storage is for repositories on GitHub or GitLab.").foregroundStyle(.secondary)
                        }
                    }
                    if let message = failure ?? model.errorMessage {
                        Section { Text(message).font(.callout).foregroundStyle(.red) }
                    }
                }
                // Rows on the navy, not the system grey (GITKITTIE-095).
                .themedRows()
            }
            .themedList()
            .navigationTitle("Picture Storage")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task { await refresh() }
    }

    private func turnOn(_ repo: AddedRepo) {
        isWorking = true
        Task {
            _ = await model.enableMediaStore(for: repo)
            await refresh()
            isWorking = false
        }
    }

    private func refresh() async {
        defer { isLoading = false }
        guard let repo = model.activeRepo else { return }
        do { status = try await model.mediaStoreStatus(for: repo); failure = nil }
        catch { failure = error.localizedDescription }
    }
}

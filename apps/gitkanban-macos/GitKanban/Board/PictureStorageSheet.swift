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
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(
                title: "Picture Storage",
                detail: "Screenshots and photos attached to tasks and reviews. They are compressed before they are saved."
            )

            if isLoading {
                ProgressView().controlSize(.small)
            } else if let status, status.usesStore {
                onContent(status)
            } else if let repo = model.activeRepo, model.canUseMediaStore(repo) {
                offContent(repo)
            } else {
                Text("Picture storage is for repositories on GitHub or GitLab.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let message = failure ?? model.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
        .task { await refresh() }
    }

    private func onContent(_ status: MediaStoreStatus) -> some View {
        SettingsPanel {
            SettingsRow(icon: "photo.on.rectangle", tint: .green, title: "Pictures are stored outside the repository",
                        detail: "The repository keeps a small reference to each picture.") { EmptyView() }
            SettingsDivider()
            SettingsRow(icon: "server.rack", tint: .gray, title: "Service") {
                Text(status.service ?? "").font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let usage = status.usage {
                SettingsDivider()
                SettingsRow(icon: "internaldrive", tint: .gray, title: "In the store") {
                    Text("\(usage.objects) \(usage.objects == 1 ? "picture" : "pictures"), "
                         + ByteCountFormatter.string(fromByteCount: Int64(usage.bytes), countStyle: .file))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func offContent(_ repo: AddedRepo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsPanel {
                SettingsRow(icon: "photo.on.rectangle", tint: .gray, title: "Pictures are stored in the repository",
                            detail: "Compressed, as files in the repository's history.") {
                    Button("Store Pictures Outside the Repository") { turnOn(repo) }
                        .controlSize(.small)
                        .disabled(isWorking)
                    if isWorking { ProgressView().controlSize(.small) }
                }
            }
            Text("New pictures then live in the GitKittie media service and the repository keeps a reference to each. Anyone who can read the repository can read its pictures, because the reference includes the key to the store. Older versions of the apps will not show them. Pictures already in the repository stay where they are.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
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

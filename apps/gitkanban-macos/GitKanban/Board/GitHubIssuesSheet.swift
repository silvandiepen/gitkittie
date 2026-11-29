#if GITPONT_ISSUES
import SwiftUI
import GitKanbanKit
import GitPontCore

/// A read-only lane of repository issues. Issue records stay on GitHub; this view only
/// reads and offers a direct link to the canonical issue.
struct GitHubIssuesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("GitHub Issues").font(.title2.weight(.semibold))
                    Text(model.activeRepo?.fullName ?? "Repository")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if model.isLoadingGitHubIssues { ProgressView().controlSize(.small) }
            }
            if let error = model.githubIssuesError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red)
            }
            if model.githubIssues.isEmpty && model.isLoadingGitHubIssues {
                ContentUnavailableView("Loading issues", systemImage: "ladybug")
            } else if model.githubIssues.isEmpty && model.githubIssuesError == nil && !model.githubIssuesHasMore {
                ContentUnavailableView("No issues", systemImage: "checkmark.circle",
                                       description: Text("This repository has no issues."))
            } else {
                List(model.githubIssues) { issue in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(issue.title).font(.headline).lineLimit(2)
                            Spacer(minLength: 12)
                            Text("#\(issue.number)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 10) {
                            Label(issue.state.rawValue.capitalized, systemImage: issue.state == .open ? "circle" : "checkmark.circle")
                            if !issue.labels.isEmpty { Text(issue.labels.joined(separator: " · ")) }
                            Spacer()
                            Button("Open on GitHub") { openURL(issue.webURL) }
                                .buttonStyle(.link)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                    .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
            }
            if model.githubIssuesHasMore || model.githubIssuesError != nil {
                HStack {
                    Spacer()
                    if model.githubIssuesError != nil {
                        Button("Retry") { Task { await model.retryGitHubIssues() } }
                    } else {
                        Button("Load More") { Task { await model.loadGitHubIssues(nextPage: true) } }
                    }
                }
                .disabled(model.isLoadingGitHubIssues)
            }
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 400)
        .task(id: model.activeRepo?.id) { await model.loadGitHubIssues() }
    }
}
#endif

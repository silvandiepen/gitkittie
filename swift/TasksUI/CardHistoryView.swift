import GitKanbanKit
import GitKittieKit
import SwiftUI

/// A task's history (GKT-018): one line per change ("Priority: P2 → P1", "To do → In Progress"),
/// when, and who, newest first and grouped by day, with the activity log's comments among them.
/// Read from the local store, so it is there at once and offline.
struct CardHistoryView: View {
    @Environment(AppModel.self) private var model
    let card: Card
    @State private var days: [HistoryDay] = []
    @State private var loaded = false

    /// Re-read when the task's text or lane changes.
    private var reloadKey: String { "\(card.id)|\(card.fields.updatedAt ?? "")|\(card.body.count)|\(card.fields.status)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if days.isEmpty {
                Text(loaded ? "No changes seen yet. Edits made here, and changes read from git, show up here."
                            : "Reading history…")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
            }
            ForEach(days) { day in
                VStack(alignment: .leading, spacing: 8) {
                    Text(CardHistoryTimeline.dayTitle(day.day)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(day.lines) { line in row(line) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: reloadKey) { await load() }
        .accessibilityIdentifier("cardHistory")
    }

    private func load() async {
        let changes = await model.history(of: card)
        let lines = CardHistoryTimeline.lines(changes: changes, activity: CardActivity.entries(in: card.body),
                                              lanes: model.board?.config.lanes ?? [])
        days = CardHistoryTimeline.grouped(lines)
        loaded = true
    }

    private func row(_ line: HistoryLine) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol(line)).font(.callout).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.kind == .comment ? MarkdownPage.inline(line.summary) : AttributedString(line.summary))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(line.at.formatted(.relative(presentation: .named)))
                    if let who = line.who { Text("· \(who)") }
                }
                .font(.caption).foregroundStyle(.secondary)
                .help(line.at.formatted(date: .abbreviated, time: .shortened))
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func symbol(_ line: HistoryLine) -> String {
        switch line.kind {
        case .comment: return "text.bubble"
        case .laneMove: return "arrow.right.square"
        case .change:
            switch line.field {
            case "Priority": return "flag"
            case "Due": return "calendar"
            case "Assignee": return "person"
            case "Labels": return "tag"
            case "Description": return "text.alignleft"
            default: return "pencil"
            }
        }
    }
}

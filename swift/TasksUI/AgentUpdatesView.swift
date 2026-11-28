import GitKanbanKit
import SwiftUI

/// Updates across the boards on this device, with a compact progress overview.
public struct AgentUpdatesView: View {
    @Environment(AppModel.self) private var model
    @State private var boardID: String?
    @State private var agent: String?
    @State private var kind: AgentUpdate.Kind?

    private var agents: [String] { Array(Set(model.agentUpdates.map { $0.update.agent })).sorted() }
    private var feed: [BoardAgentUpdate] {
        model.agentUpdates.filter { (boardID == nil || $0.boardID == boardID) && (agent == nil || $0.update.agent == agent) && (kind == nil || $0.update.kind == kind) }
    }

    public init() {}

    public var body: some View {
        List {
            Section("Project progress") {
                ForEach(model.boardProgress) { summary in
                    if boardID == nil || boardID == summary.boardID {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(summary.boardName).font(.headline)
                            Text(summary.lanes.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary)
                            ForEach(summary.latestByCard.keys.sorted(), id: \.self) { card in
                                if let update = summary.latestByCard[card] {
                                    Text("\(card) · \(update.text)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }.padding(.vertical, 4)
                    }
                }
            }
            Section("Updates") {
                HStack {
                    Picker("Board", selection: $boardID) {
                        Text("All Boards").tag(String?.none)
                        ForEach(model.boardProgress) { Text($0.boardName).tag(Optional($0.boardID)) }
                    }
                    Picker("Agent", selection: $agent) {
                        Text("All Agents").tag(String?.none)
                        ForEach(agents, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                    Picker("Kind", selection: $kind) {
                        Text("All Kinds").tag(AgentUpdate.Kind?.none)
                        ForEach(AgentUpdate.Kind.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(Optional($0)) }
                    }
                }
                ForEach(feed) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.update.kind.rawValue.capitalized).font(.caption.weight(.semibold))
                            Text(item.boardName).font(.caption).foregroundStyle(.secondary)
                            Text(item.update.agent).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text(item.update.timestamp).font(.caption2).foregroundStyle(.tertiary)
                        }
                        if let card = item.update.cardID, let task = model.allTasks.first(where: { $0.repo.id + "|" + $0.board.folder == item.boardID })?.open.first(where: { $0.card.id == card }), let tasks = model.allTasks.first(where: { $0.repo.id + "|" + $0.board.folder == item.boardID }) {
                            Button(card) { Task { await model.openTask(task, on: tasks) } }.font(.caption.monospaced())
                        } else if let card = item.update.cardID { Text(card).font(.caption.monospaced()).foregroundStyle(.secondary) }
                        Text(item.update.text).textSelection(.enabled)
                        if let review = item.update.review { Text("Review: \(review)").font(.caption).foregroundStyle(.secondary) }
                    }.padding(.vertical, 4)
                }
                if feed.isEmpty && !model.isLoadingAgentUpdates { ContentUnavailableView("No Updates", systemImage: "bubble.left.and.bubble.right") }
            }
        }
        .navigationTitle("Updates")
        .overlay { if model.isLoadingAgentUpdates { ProgressView().controlSize(.small) } }
        .task { await model.loadAllTasks(); await model.loadAgentUpdates() }
        .refreshable { await model.loadAllTasks(); await model.loadAgentUpdates() }
    }
}

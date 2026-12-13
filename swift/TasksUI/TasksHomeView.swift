import GitKanbanKit
import GitKittieKit
import SwiftUI

/// Home (GKT-018): what needs you across every board — overdue, due this week, in progress
/// (yours first), recently changed. Built from the local store, so it is there at once and
/// works offline. A tap opens the task on its board.
struct TasksHomeView: View {
    @Environment(AppModel.self) private var model
    /// Called just before a task is opened (the iPhone closes its sheet).
    var willOpen: () -> Void = {}
    @State private var sections = HomeSections()
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if sections.isEmpty {
                    ContentUnavailableView(loaded ? "Nothing needs you" : "Reading boards…",
                                           systemImage: loaded ? "checkmark.circle" : "clock",
                                           description: Text(loaded ? "No overdue, due, in-progress or recently changed tasks on the boards read on this device."
                                                                    : "Home fills from the local store."))
                        .frame(maxWidth: .infinity, minHeight: 240)
                }
                section("Overdue", "exclamationmark.circle", sections.overdue, tint: .red)
                section("Due this week", "calendar", sections.dueThisWeek, tint: .orange)
                section("In progress", "play.circle", sections.inProgress, tint: .blue)
                section("Recently changed", "clock.arrow.circlepath", sections.recentlyChanged, tint: .secondary)
            }
            .padding(20)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await reload() }
        .onChange(of: model.isLoadingAllTasks) { _, loading in if !loading { Task { await reload() } } }
        .accessibilityIdentifier("home")
    }

    private func reload() async {
        sections = await model.homeSections()
        loaded = true
    }

    @ViewBuilder
    private func section(_ title: String, _ symbol: String, _ items: [HomeItem], tint: Color) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Text(title).font(.headline)
                    Text("\(items.count)").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        Button { willOpen(); Task { await model.openStoredCard(item.card) } } label: { row(item) }
                            .buttonStyle(.plain)
                        if item.id != items.last?.id { Divider().padding(.leading, 14) }
                    }
                }
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.stroke))
            }
        }
    }

    private func row(_ item: HomeItem) -> some View {
        let card = item.card
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if item.isMine { Image(systemName: "person.fill").font(.caption2).foregroundStyle(.tint).accessibilityLabel("Yours") }
                    Text(card.title.isEmpty ? card.id : card.title).font(.callout).lineLimit(2)
                }
                Text([model.boardName(of: card), CardHistoryTimeline.laneName(card.lane, [])].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let late = item.daysLate, late > 0 {
                Text(late == 1 ? "1 day late" : "\(late) days late").font(.caption).foregroundStyle(.red)
            } else if let day = item.dueDay {
                Text(day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))).font(.caption).foregroundStyle(.secondary)
            } else if let updated = card.updatedAt, let date = CardDates.date(updated) {
                Text(date.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

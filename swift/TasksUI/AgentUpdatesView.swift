import GitKanbanKit
import SwiftUI

/// Updates across the boards on this device.
public struct AgentUpdatesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var openingError: String?
    @State private var openingTask = false
    @State private var boardID: String?
    @State private var agent: String?
    @State private var kind: AgentUpdate.Kind?
    @State private var showingProgress = false
    @State private var selected: BoardAgentUpdate?
    @State private var readFilter: ReadFilter = .unseen
    @State private var isSelecting = false
    @State private var selection: Set<BoardAgentUpdate.ID> = []

    private enum ReadFilter: String, CaseIterable {
        case all = "All"
        case unseen = "Unseen"
        case seen = "Seen"
    }

    private var agents: [String] { Set(model.agentUpdates.map(\.update.agent)).sorted() }
    private var boards: [UpdateBoard] {
        model.addedRepos.flatMap { repo in
            repo.boards.map { UpdateBoard(id: "\(repo.id)|\($0.folder)", name: $0.name) }
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }
    private var progress: [BoardProgressSummary] {
        model.boardProgress.filter { boardID == nil || $0.boardID == boardID }
    }
    private var hasFilters: Bool { boardID != nil || agent != nil || kind != nil }
    private var warning: String? { model.providerAPIWarning ?? model.agentUpdatesRefreshWarning }
    private var visibleItems: [BoardAgentUpdate] {
        model.agentUpdates.filter {
            (boardID == nil || $0.boardID == boardID) &&
            (agent == nil || $0.update.agent == agent) &&
            (kind == nil || $0.update.kind == kind) &&
            (readFilter == .all || model.isUpdateUnseen($0) == (readFilter == .unseen))
        }
    }

    private func days(for items: [BoardAgentUpdate]) -> [UpdateDay] {
        let grouped = Dictionary(grouping: items) { $0.update.date.map { Calendar.current.startOfDay(for: $0) } }
        return grouped.map { UpdateDay(date: $0.key, items: $0.value) }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    public init() {}

    public var body: some View {
        let items = visibleItems
        let visibleIDs = Set(items.map(\.id))
        ZStack {
            feed(items: items)
                .opacity(selected == nil ? 1 : 0)
                .allowsHitTesting(selected == nil)
                .accessibilityHidden(selected != nil)
            if let selected {
                UpdateDetail(item: selected, openingError: openingError, openingTask: openingTask,
                             isUnseen: model.isUpdateUnseen(selected), goBack: closeDetail,
                             openTask: { openTask(from: selected) }, toggleSeen: { toggleSeen(selected) })
                    .id(selected.id)
            }
        }
        .background(Theme.window.ignoresSafeArea())
        .navigationTitle("Updates")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting { selectionBar(visibleIDs: visibleIDs) }
        }
        .onChange(of: visibleIDs) { _, ids in selection.formIntersection(ids) }
        #if os(macOS)
        .onExitCommand {
            if selected != nil && !openingTask { closeDetail() }
            else if isSelecting { endSelection() }
        }
        #else
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.window, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        #endif
        .task { await model.loadAgentUpdates() }
    }

    private func feed(items: [BoardAgentUpdate]) -> some View {
        let days = days(for: items)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                inboxControls(hasItems: !items.isEmpty)
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .themedBar(in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("updatesWarning")
                }
                if !boards.isEmpty { progressDisclosure }
                if days.isEmpty {
                    if model.isLoadingAgentUpdates {
                        ProgressView("Loading updates…")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    } else if warning == nil {
                        ContentUnavailableView {
                            Label(emptyTitle, systemImage: "bubble.left.and.bubble.right")
                        } actions: {
                            if hasFilters { Button("Clear Filters", action: clearFilters) }
                        }
                    }
                }
                ForEach(days) { day in
                    Section {
                        ForEach(day.items) { item in
                            row(item)
                        }
                    } header: {
                        Text(day.heading)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                if model.hasOlderAgentUpdates {
                    historyFooter(autoLoad: items.count >= 8)
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await model.loadAgentUpdates() }
    }

    private func historyFooter(autoLoad: Bool) -> some View {
        VStack {
            if model.isLoadingOlderAgentUpdates {
                ProgressView("Loading older updates…")
            } else {
                Button("Load Older Updates") {
                    Task { await model.loadOlderAgentUpdates() }
                }
                .buttonStyle(.bordered)
                .disabled(model.isLoadingAgentUpdates)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            guard autoLoad, selected == nil, !isSelecting, warning == nil else { return }
            Task { await model.loadOlderAgentUpdates() }
        }
    }

    private var emptyTitle: String {
        if hasFilters { return "No matching updates" }
        if readFilter == .unseen { return "No unseen updates" }
        if readFilter == .seen { return "No seen updates" }
        return "No updates yet"
    }

    private func row(_ item: BoardAgentUpdate) -> some View {
        let isUnseen = model.isUpdateUnseen(item)
        let isSelected = selection.contains(item.id)
        return Button {
            if isSelecting {
                if selection.remove(item.id) == nil { selection.insert(item.id) }
            } else {
                openingError = nil
                model.setUpdatesSeen(true, ids: [item.id])
                selected = item
            }
        } label: {
            UpdateRow(item: item, isUnseen: isUnseen, selection: isSelecting ? isSelected : nil)
        }
        .buttonStyle(UpdateRowButtonStyle(isSelected: isSelected))
        .accessibilityValue(isUnseen ? "Unseen" : "Seen")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            if !isSelecting {
                Button(isUnseen ? "Mark as Seen" : "Mark as Unseen") { toggleSeen(item) }
                Button("Select") {
                    isSelecting = true
                    selection = [item.id]
                }
            }
        }
    }

    private func inboxControls(hasItems: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Seen status", selection: $readFilter) {
                    ForEach(ReadFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 290)

                Spacer(minLength: 8)
                Button(isSelecting ? "Cancel" : "Select") {
                    if isSelecting { endSelection() }
                    else { isSelecting = true }
                }
                .buttonStyle(.bordered)
                .disabled(!hasItems && !isSelecting)
                .accessibilityIdentifier("updatesSelect")
            }
            filters
        }
        .padding(12)
        .themedBar(in: RoundedRectangle(cornerRadius: 12))
    }

    private var filters: some View {
        HStack(spacing: 8) {
            Menu {
                Picker("Project", selection: $boardID) {
                    Text("All Projects").tag(String?.none)
                    ForEach(boards) { Text($0.name).tag(Optional($0.id)) }
                }
                Picker("Agent", selection: $agent) {
                    Text("All Agents").tag(String?.none)
                    ForEach(agents, id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("Status", selection: $kind) {
                    Text("All Statuses").tag(AgentUpdate.Kind?.none)
                    ForEach(AgentUpdate.Kind.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                }
                if hasFilters {
                    Divider()
                    Button("Clear Filters", action: clearFilters)
                }
            } label: {
                Label("Filters", systemImage: "line.3.horizontal.decrease")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(hasFilters ? Theme.accentText : .primary)
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .fixedSize()
            let applied = [boards.first { $0.id == boardID }?.name, agent, kind?.label].compactMap { $0 }
            if !applied.isEmpty {
                Text(applied.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Active filters: \(applied.joined(separator: ", "))")
            }
            Spacer(minLength: 0)
            if model.isLoadingAgentUpdates && !model.agentUpdates.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Refreshing updates")
            }
        }
    }

    private func selectionBar(visibleIDs: Set<BoardAgentUpdate.ID>) -> some View {
        let selectedIDs = selection.intersection(visibleIDs)
        let allSelected = !visibleIDs.isEmpty && selectedIDs == visibleIDs
        return HStack {
            Button(allSelected ? "Deselect All" : "Select All") {
                selection = allSelected ? [] : visibleIDs
            }
            .disabled(visibleIDs.isEmpty)
            #if os(macOS)
            .keyboardShortcut("a")
            #endif
            Spacer()
            Text("\(selectedIDs.count) selected")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
            Menu("Actions") {
                Button("Mark as Seen", systemImage: "envelope.open") { applySeen(true, to: selectedIDs) }
                Button("Mark as Unseen", systemImage: "envelope.badge") { applySeen(false, to: selectedIDs) }
            }
            .disabled(selectedIDs.isEmpty)
            .accessibilityIdentifier("updatesSelectionActions")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: 900)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            Theme.bar
            Divider()
        }
    }

    private func endSelection() {
        selection.removeAll()
        isSelecting = false
    }

    private func applySeen(_ seen: Bool, to ids: Set<BoardAgentUpdate.ID>) {
        model.setUpdatesSeen(seen, ids: ids)
        endSelection()
    }

    private func toggleSeen(_ item: BoardAgentUpdate) {
        model.setUpdatesSeen(model.isUpdateUnseen(item), ids: [item.id])
    }

    private var progressDisclosure: some View {
        DisclosureGroup(isExpanded: $showingProgress) {
            if showingProgress {
                VStack(alignment: .leading, spacing: 12) {
                    if model.isLoadingUpdateProgress && progress.isEmpty {
                        ProgressView("Loading project progress…")
                    }
                    if let warning = model.updateProgressWarning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    ForEach(progress) { summary in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(summary.boardName).font(.subheadline.weight(.semibold))
                            Text(summary.lanes.sorted { $0.key < $1.key }
                                .map { "\($0.value) \($0.key)" }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(summary.latestByCard.keys.sorted(), id: \.self) { card in
                                if let update = summary.latestByCard[card] {
                                    Text("\(card) · \(update.displayTitle)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 12)
            }
        } label: {
            Label("Project Progress", systemImage: "chart.bar.xaxis")
                .font(.subheadline.weight(.semibold))
        }
        .padding(14)
        .themedBar(in: RoundedRectangle(cornerRadius: 12))
        .task(id: showingProgress) {
            if showingProgress { await model.loadAgentUpdateProgress() }
        }
    }

    private func clearFilters() {
        boardID = nil
        agent = nil
        kind = nil
    }

    private func closeDetail() {
        selected = nil
        openingError = nil
    }

    private func openTask(from item: BoardAgentUpdate) {
        guard !openingTask else { return }
        openingError = nil
        openingTask = true
        Task {
            defer { openingTask = false }
            if await model.openTask(from: item) {
                closeDetail()
                #if os(iOS)
                dismiss()
                #endif
            } else {
                openingError = "Couldn’t open the linked task."
            }
        }
    }
}

private struct UpdateBoard: Identifiable {
    let id: String
    let name: String
}

private struct UpdateDay: Identifiable {
    let date: Date?
    let items: [BoardAgentUpdate]
    var id: Date? { date }

    var heading: String {
        guard let date else { return "Updates" }
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

private extension AgentUpdate {
    var date: Date? { try? Date(timestamp, strategy: .iso8601) }

    var attachmentPaths: [String] {
        var seen = Set<String>()
        return (images ?? []).filter { seen.insert($0).inserted }
    }
}

private extension AgentUpdate.Kind {
    var label: String {
        switch self {
        case .progress: return "In Progress"
        case .question: return "Question"
        case .done: return "Done"
        case .blocked: return "Blocked"
        }
    }

    var symbol: String {
        switch self {
        case .progress: return "arrow.clockwise"
        case .question: return "questionmark.bubble"
        case .done: return "checkmark.circle"
        case .blocked: return "exclamationmark.circle"
        }
    }

    var tint: Color {
        switch self {
        case .progress: return Theme.accentText
        case .question: return .purple
        case .done: return .green
        case .blocked: return .orange
        }
    }
}

private struct UpdateRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        configuration.label
            .background(configuration.isPressed || hovered || isSelected ? Theme.card : Theme.panel, in: shape)
            .overlay {
                shape.strokeBorder(isSelected ? Theme.accent : Theme.stroke, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            #if os(macOS)
            .onHover { hovered = $0 }
            #endif
    }
}

private struct UpdateRow: View {
    let item: BoardAgentUpdate
    let isUnseen: Bool
    let selection: Bool?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let selection {
                Image(systemName: selection ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection ? Theme.accentText : .secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 7) {
                Label(item.update.kind.label, systemImage: item.update.kind.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(item.update.kind.tint)
                HStack(spacing: 7) {
                    Text(item.update.displayTitle)
                        .font(.headline.weight(isUnseen ? .bold : .semibold))
                        .foregroundStyle(.primary)
                    if isUnseen {
                        Circle().fill(Theme.accent).frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
                }
                if let summary = item.update.displaySummary {
                    Text(MarkdownPage.inline(summary))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                UpdateMetadata(item: item, compact: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if selection == nil {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(16)
    }
}

private struct UpdateMetadata: View {
    let item: BoardAgentUpdate
    let compact: Bool

    var body: some View {
        Text(metadata.joined(separator: "  ·  "))
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var metadata: [String] {
        var fields = [item.boardName, item.update.agent]
        if let date = item.update.date {
            fields.append(date.formatted(date: compact ? .omitted : .abbreviated, time: .shortened))
        }
        if compact, let card = item.update.cardID { fields.append(card) }
        let count = item.update.attachmentPaths.count
        if compact && count > 0 { fields.append(count == 1 ? "1 image" : "\(count) images") }
        return fields
    }
}

private struct UpdateDetail: View {
    let item: BoardAgentUpdate
    let openingError: String?
    let openingTask: Bool
    let isUnseen: Bool
    let goBack: () -> Void
    let openTask: () -> Void
    let toggleSeen: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                HStack {
                    Button(action: goBack) {
                        Label("All Updates", systemImage: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(openingTask)
                    Spacer()
                    Menu {
                        Button(isUnseen ? "Mark as Seen" : "Mark as Unseen", action: toggleSeen)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Update Actions")
                }

                VStack(alignment: .leading, spacing: 12) {
                    Label(item.update.kind.label, systemImage: item.update.kind.symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(item.update.kind.tint)
                    Text(item.update.displayTitle)
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                        .textSelection(.enabled)
                    UpdateMetadata(item: item, compact: false)
                    if let summary = item.update.displaySummary {
                        MarkdownPage(markdown: summary)
                            .font(.body)
                            .padding(.top, 4)
                    }
                    if let card = item.update.cardID {
                        Button(action: openTask) { Label("Open \(card)", systemImage: "arrow.up.right") }
                            .buttonStyle(.bordered)
                            .disabled(openingTask)
                    }
                    if let review = item.update.review {
                        Label("Review \(review)", systemImage: "checkmark.seal")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if let openingError {
                        Label(openingError, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
                if let detail = item.update.detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Divider()
                    MarkdownPage(markdown: detail)
                }
                if !item.update.attachmentPaths.isEmpty {
                    Divider()
                    Text("Images")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(item.update.attachmentPaths, id: \.self) { path in
                        UpdateImage(item: item, path: path)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.bottom, 40)
            .padding(.top, 10)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.window)
    }
}

private struct UpdateImage: View {
    @Environment(AppModel.self) private var model
    let item: BoardAgentUpdate
    let path: String
    @State private var image: PlatformImage?
    @State private var unavailable = false

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image).resizable().scaledToFit()
                    .accessibilityLabel("Update attachment")
            } else if unavailable {
                Label("Image unavailable", systemImage: "photo")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView("Loading image…")
            }
        }
        .task {
            guard image == nil else { return }
            do {
                let data = try await model.updateImage(path, for: item)
                image = await ReviewImageDecoder.image(from: data, maxPixel: 1600)
                unavailable = image == nil
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
    }
}

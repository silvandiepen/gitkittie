import GitKanbanKit
import GitKittieKit
import SwiftUI

// All Tasks filters (both apps): the state that survives a relaunch, the chips and menus that
// change it, and the list of results. The Mac draws a filter bar with token-style chips and an
// "Add filter" menu; the iPhone draws the same chips under the search field and a filter sheet.

/// The filter on screen, the tasks it finds, and the saved filters ("smart lists"). One for the
/// whole app, so the sidebar's smart lists and the All Tasks screen are talking about the same filter.
@MainActor @Observable
final class AllTasksFilterState {
    static let shared = AllTasksFilterState()

    private let storage = TaskFilterStorage()
    private(set) var filter: TaskFilter
    private(set) var snapshot = TaskFilterSnapshot(cards: [], context: TaskFilterContext())
    private(set) var groups: [TaskGroup] = []
    private(set) var saved: [SavedTaskFilter]
    private(set) var loaded = false
    private weak var model: AppModel?
    private var queryTask: Task<Void, Never>?

    init() {
        filter = storage.current()
        saved = storage.saved()
    }

    var total: Int { groups.reduce(0) { $0 + $1.cards.count } }
    /// The saved filter that is exactly what is on screen.
    var activeSaved: SavedTaskFilter? { saved.first { $0.filter == filter } }

    /// Read the store again (after boards were read, or a change was made).
    func reload(_ model: AppModel) async {
        self.model = model
        snapshot = await model.taskFilterSnapshot(query: filter.query)
        loaded = true
        groups = snapshot.groups(filter)
    }

    func change(_ body: (inout TaskFilter) -> Void) {
        var next = filter
        body(&next)
        guard next != filter else { return }
        let queryChanged = next.query != filter.query
        filter = next
        storage.setCurrent(next)
        groups = snapshot.groups(next)
        if queryChanged { refreshText() }
    }

    func apply(_ saved: SavedTaskFilter) { change { $0 = saved.filter } }

    func saveCurrent(named name: String) { saved = storage.save(filter, named: name) }
    func delete(_ id: UUID) { saved = storage.remove(id) }

    /// The words of the search find tasks by their text too (the store's index); a moment after typing stops.
    private func refreshText() {
        queryTask?.cancel()
        let query = filter.query
        queryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, let model = self.model else { return }
            let matches = await model.storedTextMatches(query)
            guard !Task.isCancelled, self.filter.query == query else { return }
            self.snapshot.context.textMatches = matches
            self.groups = self.snapshot.groups(self.filter)
        }
    }

    func values(_ facet: TaskFacet) -> [FacetValue] {
        TaskFilterEngine.facetValues(facet, snapshot.cards, filter, snapshot.context)
    }

    /// The board's own short fields that look like an enumeration.
    var fieldFacets: [TaskFacet] { TaskFilterEngine.enumerationFields(snapshot.cards).map(TaskFacet.field) }

    func dueCount(_ kind: DueFilter) -> Int { TaskFilterEngine.dueCount(kind, snapshot.cards, filter, snapshot.context) }

    func binding(_ facet: TaskFacet, _ value: String) -> Binding<Bool> {
        Binding(get: { self.filter.selected(facet).contains(value) },
                set: { on in self.change { f in
                    var set = f.selected(facet)
                    if on { set.insert(value) } else { set.remove(value) }
                    f.set(facet, set)
                } })
    }
}

// MARK: Chips

private extension TaskFilter {
    /// A day as the date pickers hold it.
    static func day(_ text: String?) -> Date {
        text.flatMap { CardDates.date($0) } ?? Date()
    }
    static func text(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// The look of a token: a capsule with the filter's name and what it is set to.
private struct FilterChipLabel: View {
    let text: String
    var active = true
    var showsChevron = true

    var body: some View {
        HStack(spacing: 4) {
            Text(text).lineLimit(1)
            if showsChevron { Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary) }
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(active ? Theme.accent.opacity(0.20) : Theme.panel, in: Capsule())
        .overlay(Capsule().strokeBorder(active ? Theme.accent.opacity(0.5) : Theme.stroke))
        .contentShape(Capsule())
    }
}

/// A menu of a facet's values, each ticked or not, with its count.
struct FacetMenuItems: View {
    let state: AllTasksFilterState
    let facet: TaskFacet

    var body: some View {
        let values = state.values(facet)
        if values.isEmpty { Text("Nothing to filter by") }
        ForEach(values.prefix(60)) { value in
            Toggle(isOn: state.binding(facet, value.value)) { Text("\(value.title)  (\(value.count))") }
        }
        if !state.filter.selected(facet).isEmpty {
            Divider()
            Button("Clear \(facet.title)") { state.change { $0.set(facet, []) } }
        }
    }
}

/// The due-date choices.
struct DueMenuItems: View {
    let state: AllTasksFilterState

    var body: some View {
        ForEach(DueFilter.allCases.filter { $0 != .range }, id: \.self) { kind in
            Toggle(isOn: Binding(get: { state.filter.due == kind }, set: { on in state.change { $0.due = on ? kind : nil } })) {
                Text("\(kind.title)  (\(state.dueCount(kind)))")
            }
        }
        Button("Date range…") {
            state.change { f in
                f.due = .range
                f.dueFrom = TaskFilter.text(Date())
                f.dueTo = TaskFilter.text(Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date())
            }
        }
        if state.filter.due != nil { Divider(); Button("Clear Due") { state.change { $0.due = nil } } }
    }
}

struct UpdatedMenuItems: View {
    let state: AllTasksFilterState

    var body: some View {
        ForEach(UpdatedFilter.allCases, id: \.self) { kind in
            Toggle(isOn: Binding(get: { state.filter.updated == kind }, set: { on in state.change { $0.updated = on ? kind : nil } })) {
                Text(kind.title)
            }
        }
        if state.filter.updated != nil { Divider(); Button("Clear Updated") { state.change { $0.updated = nil } } }
    }
}

/// The active filters as tokens. A token opens a menu to change it or take it away.
struct TaskFilterChips: View {
    let state: AllTasksFilterState
    @State private var editingRange = false

    private func summary(_ facet: TaskFacet) -> String {
        let titles = state.values(facet).filter { state.filter.selected(facet).contains($0.value) }.map(\.title)
        let shown = titles.isEmpty ? Array(state.filter.selected(facet)) : titles
        return "\(facet.title): " + (shown.count > 2 ? "\(shown[0]), \(shown[1]) +\(shown.count - 2)" : shown.joined(separator: ", "))
    }

    var body: some View {
        let filter = state.filter
        HStack(spacing: 6) {
            if !filter.openOnly {
                chip("Including done") { state.change { $0.openOnly = true } }
            }
            ForEach(filter.activeFacets, id: \.self) { facet in
                Menu { FacetMenuItems(state: state, facet: facet) } label: { FilterChipLabel(text: summary(facet)) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
            if let due = filter.due {
                if due == .range {
                    Button { editingRange = true } label: {
                        FilterChipLabel(text: "Due: \(filter.dueFrom ?? "…") to \(filter.dueTo ?? "…")")
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $editingRange) { rangeEditor.padding(14) }
                } else {
                    Menu { DueMenuItems(state: state) } label: { FilterChipLabel(text: due.title) }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                }
            }
            if let updated = filter.updated {
                Menu { UpdatedMenuItems(state: state) } label: { FilterChipLabel(text: "Updated: \(updated.title)") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
            if filter.claimed { chip("Picked up by an agent") { state.change { $0.claimed = false } } }
            if filter.blocked { chip("Blocked") { state.change { $0.blocked = false } } }
            if filter.hasOpenReview { chip("Has open review") { state.change { $0.hasOpenReview = false } } }
        }
    }

    private func chip(_ text: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 4) {
                Text(text)
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Theme.accent.opacity(0.20), in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.5)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(text), remove filter")
    }

    var rangeEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            DatePicker("From", selection: Binding(get: { TaskFilter.day(state.filter.dueFrom) },
                                                  set: { date in state.change { $0.dueFrom = TaskFilter.text(date) } }), displayedComponents: .date)
            DatePicker("To", selection: Binding(get: { TaskFilter.day(state.filter.dueTo) },
                                                set: { date in state.change { $0.dueTo = TaskFilter.text(date) } }), displayedComponents: .date)
        }
    }
}

/// "Add filter": every way to narrow the list.
struct AddFilterMenu: View {
    let state: AllTasksFilterState

    var body: some View {
        Menu {
            ForEach([TaskFacet.board, .lane, .assignee, .priority, .type, .label, .claimedBy], id: \.self) { facet in
                Menu(facet.title) { FacetMenuItems(state: state, facet: facet) }
            }
            ForEach(state.fieldFacets, id: \.self) { facet in
                Menu(facet.title) { FacetMenuItems(state: state, facet: facet) }
            }
            Divider()
            Menu("Due") { DueMenuItems(state: state) }
            Menu("Updated") { UpdatedMenuItems(state: state) }
            Divider()
            Toggle("Picked up by an agent", isOn: Binding(get: { state.filter.claimed }, set: { v in state.change { $0.claimed = v } }))
            Toggle("Blocked", isOn: Binding(get: { state.filter.blocked }, set: { v in state.change { $0.blocked = v } }))
            Toggle("Has open review", isOn: Binding(get: { state.filter.hasOpenReview }, set: { v in state.change { $0.hasOpenReview = v } }))
            Toggle("Include done", isOn: Binding(get: { !state.filter.openOnly }, set: { v in state.change { $0.openOnly = !v } }))
        } label: {
            Label("Add filter", systemImage: "plus.circle").font(.caption.weight(.medium))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityIdentifier("addFilter")
    }
}

/// Sort and group.
struct SortGroupMenu: View {
    let state: AllTasksFilterState

    var body: some View {
        Menu {
            Picker("Sort by", selection: Binding(get: { state.filter.sort }, set: { v in state.change { $0.sort = v } })) {
                ForEach(TaskSort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Group by", selection: Binding(get: { state.filter.group }, set: { v in state.change { $0.group = v } })) {
                ForEach(TaskGrouping.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } label: {
            Label("Sort and group", systemImage: "arrow.up.arrow.down").font(.caption.weight(.medium))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityIdentifier("sortAndGroup")
    }
}

/// Save the filter as a smart list, or take it back to the start.
struct SaveFilterButton: View {
    let state: AllTasksFilterState
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        Button { name = ""; naming = true } label: { Label("Save filter", systemImage: "bookmark").font(.caption.weight(.medium)) }
            .buttonStyle(.plain)
            .disabled(!state.filter.isNarrowed || state.activeSaved != nil)
            .help("Save this filter as a smart list")
            .alert("Save Filter", isPresented: $naming) {
                TextField("Name", text: $name)
                Button("Save") { state.saveCurrent(named: name) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("It shows under All Tasks, on this device.") }
            .accessibilityIdentifier("saveFilter")
    }
}

/// The Mac's filter bar.
struct TaskFilterBar: View {
    let state: AllTasksFilterState

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    TaskFilterChips(state: state)
                    AddFilterMenu(state: state)
                }
            }
            Spacer(minLength: 0)
            SortGroupMenu(state: state)
            SaveFilterButton(state: state)
            if state.filter.isNarrowed {
                Button("Clear") { state.change { $0 = $0.cleared() } }
                    .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .accessibilityIdentifier("clearFilters")
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
        .accessibilityIdentifier("taskFilterBar")
    }
}

// MARK: Results

/// The tasks that pass the filter, in groups.
struct TaskResultsList: View {
    @Environment(AppModel.self) private var model
    let state: AllTasksFilterState
    var willOpen: () -> Void = {}

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if state.groups.isEmpty {
                    ContentUnavailableView(state.loaded ? "No tasks match" : "Reading boards…",
                                           systemImage: state.loaded ? "line.3.horizontal.decrease.circle" : "clock",
                                           description: Text(state.loaded ? "Nothing on the boards read on this device matches these filters."
                                                                          : "The list fills from the local store."))
                        .frame(maxWidth: .infinity, minHeight: 240)
                }
                ForEach(state.groups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        if state.filter.group != .none {
                            HStack(spacing: 8) {
                                Text(group.title).font(.headline)
                                Text("\(group.cards.count)").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                            }
                            .accessibilityAddTraits(.isHeader)
                        }
                        VStack(spacing: 0) {
                            ForEach(group.cards, id: \.path) { card in
                                Button { willOpen(); Task { await model.openStoredCard(card) } } label: { row(card) }
                                    .buttonStyle(.plain)
                                if card.path != group.cards.last?.path { Divider().padding(.leading, 14) }
                            }
                        }
                        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.stroke))
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("taskResults")
    }

    private func row(_ card: StoredCard) -> some View {
        let context = state.snapshot.context
        let day = HomeBucketing.dueDay(card.due, calendar: context.calendar)
        let late = day.map { $0 < context.calendar.startOfDay(for: context.now) && !TaskFilterEngine.isDone(card) } ?? false
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title.isEmpty ? card.id : card.title).font(.callout).lineLimit(2)
                Text([model.boardName(of: card), CardHistoryTimeline.laneName(card.lane, []), card.assignee.map { $0.isEmpty ? "" : "@" + $0.trimmingCharacters(in: CharacterSet(charactersIn: "@")) } ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if TaskFilterEngine.isBlocked(card) { Image(systemName: "hand.raised.fill").foregroundStyle(.red).accessibilityLabel("Blocked") }
            if TaskFilterEngine.isClaimed(card, now: context.now) {
                Image(systemName: "sparkles").foregroundStyle(.purple).accessibilityLabel("Picked up by \(card.fields["picked_up_by"] ?? "an agent")")
            }
            if context.openReviews.contains(TaskKey.review(card)) {
                Image(systemName: "checkmark.seal").foregroundStyle(.orange).accessibilityLabel("Has an open review")
            }
            if let priority = card.priority, !priority.isEmpty {
                Text(priority).font(.caption.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            if let day {
                Text(day.formatted(.dateTime.day().month(.abbreviated))).font(.caption).foregroundStyle(late ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// What All Tasks shows under its toolbar: Home when nothing narrows the list, otherwise the filtered list.
struct AllTasksContent: View {
    @Environment(AppModel.self) private var model
    let mode: String
    var forceList = false
    var willOpen: () -> Void = {}
    private let state = AllTasksFilterState.shared

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            TaskFilterBar(state: state)
            #else
            if state.filter.isNarrowed {
                ScrollView(.horizontal, showsIndicators: false) { TaskFilterChips(state: state).padding(.horizontal, 16) }
                    .padding(.vertical, 6)
            }
            #endif
            if mode == "home" && !forceList && !state.filter.isNarrowed {
                TasksHomeView(willOpen: willOpen)
            } else {
                TaskResultsList(state: state, willOpen: willOpen)
            }
        }
        .task { await state.reload(model) }
        .onChange(of: model.isLoadingAllTasks) { _, loading in if !loading { Task { await state.reload(model) } } }
        .onChange(of: model.allTasksCount) { _, _ in Task { await state.reload(model) } }
    }
}

// MARK: iPhone filter sheet

#if os(iOS)
struct TaskFilterSheet: View {
    let state: AllTasksFilterState
    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Sort and group") {
                    Picker("Sort by", selection: Binding(get: { state.filter.sort }, set: { v in state.change { $0.sort = v } })) {
                        ForEach(TaskSort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Group by", selection: Binding(get: { state.filter.group }, set: { v in state.change { $0.group = v } })) {
                        ForEach(TaskGrouping.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Section("Show") {
                    Toggle("Include done", isOn: Binding(get: { !state.filter.openOnly }, set: { v in state.change { $0.openOnly = !v } }))
                    Toggle("Picked up by an agent", isOn: Binding(get: { state.filter.claimed }, set: { v in state.change { $0.claimed = v } }))
                    Toggle("Blocked", isOn: Binding(get: { state.filter.blocked }, set: { v in state.change { $0.blocked = v } }))
                    Toggle("Has open review", isOn: Binding(get: { state.filter.hasOpenReview }, set: { v in state.change { $0.hasOpenReview = v } }))
                }
                Section("Filter by") {
                    ForEach([TaskFacet.board, .lane, .assignee, .priority, .type, .label, .claimedBy] + state.fieldFacets, id: \.self) { facet in
                        NavigationLink {
                            List {
                                ForEach(state.values(facet)) { value in
                                    Toggle(isOn: state.binding(facet, value.value)) {
                                        HStack { Text(value.title); Spacer(); Text("\(value.count)").foregroundStyle(.secondary).monospacedDigit() }
                                    }
                                }
                            }
                            .navigationTitle(facet.title)
                        } label: {
                            HStack {
                                Text(facet.title)
                                Spacer()
                                let count = state.filter.selected(facet).count
                                if count > 0 { Text("\(count)").foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                Section("Due") {
                    Picker("Due", selection: Binding(get: { state.filter.due }, set: { v in state.change { f in
                        f.due = v
                        if v == .range, f.dueFrom == nil { f.dueFrom = TaskFilter.text(Date()); f.dueTo = TaskFilter.text(Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()) }
                    } })) {
                        Text("Any").tag(DueFilter?.none)
                        ForEach(DueFilter.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    if state.filter.due == .range {
                        DatePicker("From", selection: Binding(get: { TaskFilter.day(state.filter.dueFrom) }, set: { d in state.change { $0.dueFrom = TaskFilter.text(d) } }), displayedComponents: .date)
                        DatePicker("To", selection: Binding(get: { TaskFilter.day(state.filter.dueTo) }, set: { d in state.change { $0.dueTo = TaskFilter.text(d) } }), displayedComponents: .date)
                    }
                    Picker("Updated", selection: Binding(get: { state.filter.updated }, set: { v in state.change { $0.updated = v } })) {
                        Text("Any time").tag(UpdatedFilter?.none)
                        ForEach(UpdatedFilter.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                }
                Section {
                    Button("Save as Smart List…") { name = ""; naming = true }
                        .disabled(!state.filter.isNarrowed || state.activeSaved != nil)
                    Button("Clear Filters", role: .destructive) { state.change { $0 = $0.cleared() } }
                        .disabled(!state.filter.isNarrowed)
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert("Save Filter", isPresented: $naming) {
                TextField("Name", text: $name)
                Button("Save") { state.saveCurrent(named: name) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("It shows in the All Tasks menu, on this device.") }
        }
        .presentationDetents([.large])
    }
}
#endif

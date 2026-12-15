import AppKit
import GitKanbanKit
import GitKittieKit
import SwiftUI
import UniformTypeIdentifiers

extension ToolbarContent {
    @ToolbarContentBuilder
    func tasksToolbarSurface() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

private extension View {
    func tasksToolbarCapsule() -> some View {
        background(Theme.panel.opacity(0.70), in: Capsule())
            .overlay {
                Capsule().strokeBorder(Theme.stroke, lineWidth: 1).allowsHitTesting(false)
            }
    }
}

/// The board for the active project, in **lanes** (horizontal kanban) or **list** mode.
/// Backlog lanes are ordered last. Click a card for its detail; drag between lanes to
/// move. Edits commit over the provider API (git-pont) and reload.
struct BoardScreen: View {
    @Environment(AppModel.self) private var model
    @State private var showNewProject = false
    @State private var betterFolder: String?
    @State private var showLiveUpdates = false
    @State private var settingsProject: BoardProject?
    @State private var setupProject: BoardProject?
    @State private var setupConfig: DetectedBoardConfig?
    @State private var offeredSetup: Set<String> = []
    @State private var searchFocusRequest = 0

    private var projects: [BoardProject] { model.workspace?.projects ?? [] }

    @State private var isImageDropTargeted = false

    var body: some View {
        @Bindable var model = model
        return boardContent
        // A screenshot (file, the screenshot thumbnail, or image data from another app)
        // dropped anywhere on the board starts a task with it. A lane takes the drop
        // itself; anywhere else it goes to the lane a new task starts in.
        .onDrop(of: [.image, .fileURL], isTargeted: $isImageDropTargeted) { providers in
            guard model.board != nil, TaskImage.canLoad(from: providers) else { return false }
            // Should the lane under the pointer not have taken the drop itself, it still goes there.
            let laneID = ImageDropHover.shared.laneID
            ImageDropHover.shared.laneID = nil
            Task { model.startTask(fromImages: await TaskImage.load(from: providers), onLaneID: laneID) }
            return true
        }
        .overlay { boardImageDropTarget }
        .background(BoardThemeBackdrop())
        .inspector(isPresented: Binding(
            get: { model.selectedCard != nil },
            set: { if !$0 { model.selectedCard = nil } }
        )) {
            if let card = model.selectedCard {
                CardDetailInspector(card: card)
                    .environment(model)
                    .background(Theme.panel.ignoresSafeArea())
                    .inspectorColumnWidth(min: 340, ideal: 400, max: 500)
            }
        }
        // The board's name is the title beside the sidebar toggle.
        .navigationTitle(model.selectedProject?.name ?? "Tasks")
        .overlay(alignment: .top) { savingBanner }
        .toolbar { toolbarContent }
        .onChange(of: model.isShowingSearch) { _, wanted in
            if wanted {
                model.isShowingSearch = false
                searchFocusRequest += 1
            }
        }
        .sheet(item: $model.newTaskLane) { lane in NewTaskSheet(lane: lane).environment(model) }
        .sheet(isPresented: $model.showQuickCreate) { QuickCreateSheet().environment(model) }
        .sheet(isPresented: $showNewProject) { ProjectSheet(editing: nil).environment(model) }
        .sheet(isPresented: $showLiveUpdates) { LiveUpdatesSheet().environment(model) }
        .sheet(item: $settingsProject) { project in ProjectSheet(editing: project).environment(model) }
        .sheet(item: $setupProject) { project in ProjectSheet(editing: project, prefill: setupConfig).environment(model) }
        .task(id: model.selectedProject?.id) { await maybeOfferSetup() }
        // "Board Settings…" on a board in the sidebar asks for the open board's settings.
        .onChange(of: model.wantsProjectSettings, initial: true) { _, wanted in
            guard wanted, let project = model.selectedProject else { return }
            model.wantsProjectSettings = false
            settingsProject = project
        }
        .onChange(of: model.wantsNewProject, initial: true) { _, wanted in
            if wanted { model.wantsNewProject = false; showNewProject = true }
        }
        .onChange(of: model.wantsLiveUpdates, initial: true) { _, wanted in
            if wanted { model.wantsLiveUpdates = false; showLiveUpdates = true }
        }
    }

    @ViewBuilder private var boardContent: some View {
        if model.isLoadingBoard && model.board == nil {
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading \(model.activeRepo?.boards.first { $0.folder == model.activeBoardFolder }?.name ?? "board")…")
                    .font(.headline)
                Text(model.activeRepo?.kind.isFolder == true ? "Reading the folder" : "Reading the cards from \(model.activeRepo?.fullName ?? "the repository")")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.openBoardIsEmpty {
            // Nothing in it: say so, and offer the folder that was probably meant.
            ContentUnavailableView {
                Label("No cards in \(model.activeBoardFolder ?? "this folder")", systemImage: "tray")
            } description: {
                if let betterFolder {
                    Text("This folder has no cards in any lane. There is a board at \(betterFolder).")
                } else {
                    Text("This folder has no cards in any lane. If the board lives in another folder, pick it with Browse Boards… in the sidebar.")
                }
            } actions: {
                if model.boardHasNoLanes, model.activeRepo?.kind.isFolder == false {
                    Button("Set Up a Board Here") { Task { await model.setUpBoardHere() } }
                        .buttonStyle(.borderedProminent)
                }
                if let betterFolder {
                    Button("Use \(betterFolder) Instead") { Task { await model.moveOpenBoard(to: betterFolder) } }
                        .buttonStyle(.borderedProminent)
                }
                if let lane = model.board?.columns.first?.lane { Button("New Task") { model.newTaskLane = lane } }
            }
            .task(id: model.activeBoardFolder) { betterFolder = await model.betterFolderForOpenBoard() }
        } else if let board = model.board {
            VStack(spacing: 0) {
                header
                switch model.boardViewMode {
                case .lanes: LanesView(columns: displayColumns(board))
                case .list: ListBoardView(columns: displayColumns(board))
                case .calendar: CalendarBoardView(columns: displayColumns(board))
                }
            }
        } else {
            ContentUnavailableView("No board", systemImage: "square.stack.3d.up",
                                   description: Text("This repo has no project boards."))
        }
    }

    /// While an image is dragged over the board but not over a lane: the whole board is
    /// the target, and says where the task will go.
    @ViewBuilder private var boardImageDropTarget: some View {
        if isImageDropTargeted, ImageDropHover.shared.laneID == nil, model.board != nil,
           let lane = model.laneForDroppedImages(onLaneID: nil) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [10, 7]))
                    .background(Theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                Label("Drop to make a task in \(lane.name)", systemImage: "photo.badge.plus")
                    .font(.headline)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .themedBar(in: Capsule())
            }
            .padding(10)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    @ViewBuilder private var savingBanner: some View {
        if model.isSaving {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Saving…").font(.caption) }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .themedBar(in: Capsule())
                .padding(.top, 8)
        }
    }

    /// What is on screen, with a + for a new task and the board's own menu.
    private var header: some View {
        HStack(spacing: 10) {
            // The board's name is the title beside the sidebar toggle; only a repository with several boards needs the picker here.
            if let project = model.selectedProject, projects.count > 1 {
                Menu {
                    if projects.count > 1 {
                        Picker("Project", selection: Binding(
                            get: { model.selectedProject?.id ?? "" },
                            set: { id in if let project = projects.first(where: { $0.id == id }) { Task { await model.selectProject(project) } } }
                        )) {
                            ForEach(projects) { project in
                                HStack {
                                    Image(systemName: project.config.icon ?? "folder")
                                        .foregroundStyle(Color(boardColor: project.config.color))
                                    Text(project.name)
                                }.tag(project.id)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: project.config.icon ?? "folder")
                            .font(.caption)
                            .foregroundStyle(Color(boardColor: project.config.color))
                        Text(project.name).font(.title3.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
                        if projects.count > 1 { Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary) }
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .accessibilityLabel("Project, \(project.name)")
            }
            if let lane = firstLane {
                Menu {
                    AddTaskMenuItems(lane: lane)
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(.quaternary, in: Circle())
                } primaryAction: {
                    model.newTaskLane = lane
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("New task")
                .accessibilityLabel("New task")
                .accessibilityIdentifier("boardNewTask")
            }
            if model.hasActiveFilters {
                Button { model.clearFilters() } label: {
                    Label("Filtered", systemImage: "xmark.circle.fill").font(.caption)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Clear filters")
            }
            Spacer()
            overflowMenu
        }
        .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 4)
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        // Without a sidebar (the demo) this is the way back.
        if model.isDemo {
            ToolbarItem(placement: .navigation) {
                Button { model.closeRepo() } label: {
                    HStack(spacing: 2) { Image(systemName: "chevron.left"); Text("Boards") }
                }
                .buttonStyle(.plain)
            }
            .tasksToolbarSurface()
        }
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                boardModeSwitcher
                filterMenu
                searchField
            }
        }
        .tasksToolbarSurface()
    }

    private var boardModeSwitcher: some View {
        HStack(spacing: 2) {
            viewMode("Board", .lanes)
            viewMode("List", .list)
            viewMode("Calendar", .calendar)
        }
        .padding(3)
        .tasksToolbarCapsule()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Board view")
        .accessibilityIdentifier("boardViewMode")
    }

    private func viewMode(_ title: String, _ mode: BoardViewMode) -> some View {
        let selected = model.boardViewMode == mode
        return Button { model.boardViewMode = mode } label: {
            Text(title)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(selected ? Color.primary.opacity(0.14) : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var searchField: some View {
        @Bindable var model = model
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            ToolbarSearchInput(text: $model.searchText, focusRequest: searchFocusRequest)
            if model.searchText.isEmpty {
                Text("⌘K").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                Button {
                    model.searchText = ""
                    searchFocusRequest += 1
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(width: 218, height: 32)
        .tasksToolbarCapsule()
    }

    /// A task matches the search when its title, id, people, labels or text contain it.
    private func matchesSearch(_ card: Card) -> Bool {
        TaskSearch.score(card, query: model.searchText) != nil
    }

    private func isShown(_ card: Card) -> Bool { model.matchesFilters(card) && matchesSearch(card) }

    private func maybeOfferSetup() async {
        guard model.boardNeedsSetup, let project = model.selectedProject,
              !offeredSetup.contains(project.id) else { return }
        offeredSetup.insert(project.id)
        setupConfig = await model.detectConfig(for: project)
        setupProject = project
    }

    private var firstLane: Lane? {
        model.board?.config.lanes.first { !$0.folder.isEmpty && !$0.isBacklog }
            ?? model.board?.config.lanes.first { !$0.folder.isEmpty }
    }

    private var overflowMenu: some View {
        Menu {
            if !model.isDemo {
                Button("Live Updates…", systemImage: "dot.radiowaves.left.and.right") { showLiveUpdates = true }
            }
            Button("New Project…", systemImage: "plus") { showNewProject = true }
            if let project = model.selectedProject {
                Button("Board Settings…", systemImage: "gearshape") { settingsProject = project }
            }
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: 26, height: 22)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Board")
        .accessibilityLabel("Board menu")
    }

    private var filterMenu: some View {
        @Bindable var model = model
        return Menu {
            // How the tasks in each lane are ordered; Board Order is the order you dragged them in.
            Picker("Sort", selection: $model.cardSort) {
                ForEach(model.cardSortOptions) { Text($0.title).tag($0) }
            }
            Divider()
            Menu("Assignee") {
                Button("Anyone") { model.filterAssignee = nil }
                ForEach(assignees, id: \.self) { a in
                    Button { model.filterAssignee = a } label: { filterLabel(a, model.filterAssignee == a) }
                }
            }
            if !priorities.isEmpty {
                Menu("Priority") {
                    Button("Any") { model.filterPriority = nil }
                    ForEach(priorities, id: \.id) { p in
                        Button { model.filterPriority = p.id } label: { filterLabel(p.name ?? p.id, model.filterPriority == p.id) }
                    }
                }
            }
            if !types.isEmpty {
                Menu("Type") {
                    Button("Any") { model.filterType = nil }
                    ForEach(types, id: \.self) { t in
                        Button { model.filterType = t } label: { filterLabel(t, model.filterType == t) }
                    }
                }
            }
            if !model.products.isEmpty {
                Menu("Product") {
                    Button("Any") { model.filterProduct = nil }
                    ForEach(model.products) { product in
                        Button { model.filterProduct = product.id } label: { filterLabel(product.name, model.filterProduct == product.id) }
                    }
                }
            }
            if model.hasActiveFilters {
                Divider()
                Button("Clear Filters", role: .destructive) { model.clearFilters() }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .foregroundStyle(model.hasActiveFilters ? Theme.accent : Color.primary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(height: 32)
        .tasksToolbarCapsule()
        .accessibilityLabel("Sort and filter")
        .help("Sort and filter")
    }

    @ViewBuilder private func filterLabel(_ text: String, _ selected: Bool) -> some View {
        if selected { Label(text, systemImage: "checkmark") } else { Text(text) }
    }

    // MARK: Data

    private var config: EffectiveConfig? { model.board?.config }
    private var assignees: [String] {
        let fromConfig = config?.users.map(\.id) ?? []
        let fromCards = model.allCards.compactMap(\.fields.assignee)
        return Array(Set(fromConfig + fromCards)).sorted()
    }
    private var priorities: [Priority] { config?.priorities ?? [] }
    private var types: [String] {
        let fromConfig = config?.types ?? []
        let fromCards = model.allCards.compactMap(\.fields.type)
        return Array(Set(fromConfig + fromCards)).sorted()
    }

    /// Filtered columns ordered pipeline-lanes → backlog lanes → uncategorised.
    private func displayColumns(_ board: LoadedBoard) -> [Column] {
        // While searching, each lane puts its best match first (the task with that number).
        let filtered = board.columns.map { Column(lane: $0.lane, cards: TaskSearch.ranked(model.sorted($0.cards.filter(isShown)), query: model.searchText) { $0 }) }
        var cols = filtered.filter { !$0.lane.isBacklog } + filtered.filter { $0.lane.isBacklog }
        let uncategorised = board.uncategorised.filter(isShown)
        if !uncategorised.isEmpty {
            cols.append(Column(
                lane: Lane(id: "_uncategorised", name: "Uncategorised", folder: "", status: ""),
                cards: model.sorted(uncategorised)
            ))
        }
        return cols
    }
}

// The window toolbar hosts its views outside the board's SwiftUI focus scope.
private struct ToolbarSearchInput: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = "Search tasks…"
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.setAccessibilityLabel("Search tasks")
        field.setAccessibilityIdentifier("boardToolbarSearch")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak field] in
                guard let field else { return }
                field.window?.makeFirstResponder(field)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, focusRequest: focusRequest) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var focusRequest: Int

        init(text: Binding<String>, focusRequest: Int) {
            self.text = text
            self.focusRequest = focusRequest
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation) else { return false }
            text.wrappedValue = ""
            control.window?.makeFirstResponder(nil)
            return true
        }
    }
}

// MARK: - Lanes (horizontal kanban)

private struct LanesView: View {
    @Environment(AppModel.self) private var model
    let columns: [Column]

    var body: some View {
        GeometryReader { geo in
            let viewport = geo.size.width
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 18) {
                    ForEach(columns) { column in
                        LaneColumn(column: column, maxHeight: geo.size.height - 24)
                            .visualEffect { content, proxy in
                                content.scaleEffect(
                                    laneScale(frame: proxy.frame(in: .scrollView(axis: .horizontal)), viewport: viewport),
                                    anchor: .top)
                            }
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 12)
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

/// 1.0 when a lane is fully inside the viewport; shrinks toward 0.85 as it scrolls off
/// either edge, so the focused lanes stay large and the rest recede subtly.
private func laneScale(frame: CGRect, viewport: CGFloat) -> CGFloat {
    let overflow = max(max(0, -frame.minX), max(0, frame.maxX - viewport))
    let width = frame.width > 0 ? frame.width : 1
    return 1 - min(1, overflow / width) * 0.15
}

private struct LaneColumn: View {
    @Environment(AppModel.self) private var model
    let column: Column
    let maxHeight: CGFloat
    @State private var isTargeted = false
    /// The pointer is over the lane: its Add task button shows (GITKITTIE-196).
    @State private var isHovered = false
    /// What hangs over the lane is an image, not a task: the drop makes a new task.
    @State private var isImageDrag = false
    /// Where the dragged task would go: the position among the lane's tasks, counted with
    /// the tasks that are on screen.
    @State private var slot: Int?
    /// Where each task on screen sits in the lane, to turn the pointer into a position.
    // Preference values are used only by the drop delegate; changing them must not
    // invalidate the lane whose layout produced them.
    @State private var cardFrames = CardFrameStore()

    private var space: String { "lane-\(column.lane.id)" }

    private var color: Color { laneColor(column.lane, model.board?.config ?? EffectiveConfig()) }
    private var isLane: Bool { !column.lane.folder.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The lane's own header: colour, name, how many, and its menu.
            HStack(spacing: 10) {
                Circle().fill(color).frame(width: 11, height: 11)
                Text(column.lane.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text("\(column.cards.count)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if isLane {
                    Menu {
                        AddTaskMenuItems(lane: column.lane)
                        if column.lane.isBacklog, !model.loadedBacklogLanes.contains(column.lane.id) {
                            Button("Load Backlog", systemImage: "tray.and.arrow.down") { Task { await model.loadBacklogLane(column.lane) } }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 20)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("\(column.lane.name) menu")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)

            if column.lane.isBacklog && !model.loadedBacklogLanes.contains(column.lane.id) {
                Button {
                    Task { await model.loadBacklogLane(column.lane) }
                } label: {
                    if model.loadingBacklogLane == column.lane.id {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else {
                        Label("Load Backlog", systemImage: "tray.and.arrow.down")
                            .font(.callout)
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.vertical, 24)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(column.cards.enumerated()), id: \.element.id) { index, card in
                            // The lane opens a gap where the dragged task will go.
                            if slot == index { dropSlot }
                            LaneCardCell(card: card)
                                .background(GeometryReader { proxy in
                                    Color.clear.preference(key: CardFrames.self,
                                                           value: [card.fields.id: proxy.frame(in: .named(space))])
                                })
                                .transition(.scale(scale: 0.8).combined(with: .opacity))
                        }
                        if let slot, slot >= column.cards.count { dropSlot }
                        if isLane {
                            // The Add button at the bottom of a lane offers both ways (GITKITTIE-150).
                            Menu {
                                AddTaskMenuItems(lane: column.lane)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "plus")
                                    Text("Add task")
                                }
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                            .accessibilityIdentifier("laneAddTask")
                            // Only on the lane under the pointer; it keeps its place, so nothing
                            // moves when it appears. ⌘N and the lane's menu still add a task.
                            .opacity(isHovered ? 1 : 0)
                            .allowsHitTesting(isHovered)
                            .animation(.easeOut(duration: 0.15), value: isHovered)
                        }
                    }
                    // Cards settle into their place with a little bounce when one arrives or leaves.
                    .animation(.bouncy(duration: 0.45, extraBounce: 0.2), value: column.cards.map(\.id))
                    .animation(.bouncy(duration: 0.3, extraBounce: 0.25), value: slot)
                }
                .onPreferenceChange(CardFrames.self) { cardFrames.frames = $0 }
            }
        }
        .frame(width: 280)
        // The full height of the board, so a task can be dropped anywhere in the lane and
        // not only on the tasks that are already there.
        .frame(height: maxHeight, alignment: .top)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .coordinateSpace(name: space)
        .onHover { isHovered = $0 }
        .background(isTargeted ? color.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(color.opacity(isTargeted ? 0.55 : 0), lineWidth: 1.5))
        // The lane the task hovers over leans in a little.
        .scaleEffect(isTargeted ? 1.015 : 1, anchor: .top)
        .animation(.bouncy(duration: 0.3, extraBounce: 0.3), value: isTargeted)
        .overlay(alignment: .top) { if isTargeted && isImageDrag { imageDropTarget } }
        .onDrop(of: LaneDrop.types, delegate: LaneDrop(
            isLane: isLane,
            entered: {
                isTargeted = true
                // A tick in the trackpad when the task crosses into a lane.
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            },
            imagesEntered: {
                isTargeted = true
                isImageDrag = true
                ImageDropHover.shared.laneID = column.lane.id
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            },
            imagesExited: {
                isTargeted = false
                isImageDrag = false
                if ImageDropHover.shared.laneID == column.lane.id { ImageDropHover.shared.laneID = nil }
            },
            droppedImages: { providers in
                ImageDropHover.shared.laneID = nil
                let laneID = column.lane.id
                Task { model.startTask(fromImages: await TaskImage.load(from: providers), onLaneID: laneID) }
            },
            moved: { point in
                let position = position(at: point)
                guard position != slot else { return }
                if slot != nil { NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now) }
                slot = position
            },
            exited: { isTargeted = false; slot = nil },
            dropped: { id, point in
                let position = position(at: point)
                isTargeted = false; slot = nil
                place(id, at: position)
            }))
    }

    /// Where a dropped image will become a task: under the lane's header, in its colour.
    private var imageDropTarget: some View {
        Label("New task from image", systemImage: "photo.badge.plus")
            .font(.callout.weight(.medium))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(color.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
            .padding(.horizontal, 8)
            .padding(.top, 54)
            .allowsHitTesting(false)
            .transition(.scale(scale: 0.8, anchor: .top).combined(with: .opacity))
    }

    private var dropSlot: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(color.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            .frame(height: 54)
            .transition(.scale(scale: 0.6, anchor: .top).combined(with: .opacity))
    }

    /// The position a task dropped at `point` takes: before the first task whose middle is
    /// below the pointer, or after the last one. Tasks scrolled out of view have no frame
    /// and are skipped, which is right: the pointer is not near them.
    private func position(at point: CGPoint) -> Int {
        for (index, card) in column.cards.enumerated() {
            if let frame = cardFrames.frames[card.fields.id], point.y < frame.midY { return index }
        }
        return column.cards.count
    }

    private func place(_ id: String, at position: Int) {
        guard isLane, let card = model.allCards.first(where: { $0.fields.id == id }) else { return }
        // "Before this task" survives filters: the lane may hold tasks that are not shown.
        let shown = column.cards.filter { $0.fields.id != id }
        let own = column.cards.firstIndex { $0.fields.id == id }
        let index = own.map { position > $0 ? position - 1 : position } ?? position
        // Sorted by date or priority, the place in the lane comes from the sort: a drop
        // within the lane changes nothing, and one from another lane only moves the task.
        if model.cardSort != .board, own != nil { return }
        let before = model.cardSort == .board && index < shown.count ? shown[index].fields.id : nil
        if own == index { return } // dropped where it was
        BoardMotion.shared.land(id)
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        Task { await model.placeCard(card, in: column.lane, before: before) }
    }
}

private struct CardFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// A non-observed reference box: updating measured frames does not schedule a new
/// SwiftUI body/layout pass, so the preference cannot feed back into its own producer.
private final class CardFrameStore {
    var frames: [String: CGRect] = [:]
}

/// A lane as the place to drop a task: reports where the pointer is while a task hangs
/// over it, and which task was let go. Images (a screenshot file, the screenshot thumbnail,
/// image data from another app) are taken too: they make a new task in the lane.
private struct LaneDrop: DropDelegate {
    static let types: [UTType] = [.utf8PlainText, .plainText, .image, .fileURL]
    static let imageTypes: [UTType] = [.image, .fileURL]

    let isLane: Bool
    let entered: () -> Void
    let imagesEntered: () -> Void
    let imagesExited: () -> Void
    let droppedImages: ([NSItemProvider]) -> Void
    let moved: (CGPoint) -> Void
    let exited: () -> Void
    let dropped: (String, CGPoint) -> Void

    func validateDrop(info: DropInfo) -> Bool { isLane }
    /// A drag is only under way while the button is held. The system still reports a
    /// position after the task was let go, which would open a gap for nothing.
    private var isDragging: Bool { NSEvent.pressedMouseButtons & 1 == 1 }
    /// A task is dragged as its id in plain text; anything holding an image or a file is not a task.
    private func isImage(_ info: DropInfo) -> Bool { info.hasItemsConforming(to: Self.imageTypes) }

    func dropEntered(info: DropInfo) {
        guard isDragging else { return }
        if isImage(info) { imagesEntered(); return }
        entered(); moved(info.location)
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isImage(info) { return DropProposal(operation: .copy) }
        if isDragging { moved(info.location) }
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) {
        if isImage(info) { imagesExited() } else { exited() }
    }

    func performDrop(info: DropInfo) -> Bool {
        if isImage(info) {
            let providers = info.itemProviders(for: Self.imageTypes)
            imagesExited()
            guard TaskImage.canLoad(from: providers) else { return false }
            droppedImages(providers)
            return true
        }
        guard let provider = info.itemProviders(for: [.utf8PlainText, .plainText]).first else { exited(); return false }
        let point = info.location
        // Close the gap now, not when the task's id has been read.
        exited()
        _ = provider.loadObject(ofClass: NSString.self) { value, _ in
            let id = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            Task { @MainActor in
                if id.isEmpty { exited() } else { dropped(id, point) }
            }
        }
        return true
    }
}

/// The lane an image hangs over while it is dragged, so the board does not also claim the
/// drop as its own ("To do") while a lane shows it will take it.
@MainActor
@Observable
final class ImageDropHover {
    static let shared = ImageDropHover()
    var laneID: String?
}

/// Which task was just dropped, so the card that shows up in its new lane can land with
/// a pop instead of simply being there.
@MainActor
@Observable
final class BoardMotion {
    static let shared = BoardMotion()
    private(set) var landing: String?

    func land(_ id: String) {
        landing = id
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if landing == id { landing = nil }
        }
    }
}

private struct LaneCardCell: View {
    @Environment(AppModel.self) private var model
    let card: Card
    private var priorities: [Priority] { model.board?.config.priorities ?? [] }
    private var isSelected: Bool { model.selectedCard?.id == card.id }
    @Environment(\.openWindow) private var openWindow
    private var isLanding: Bool { BoardMotion.shared.landing == card.fields.id }
    /// False for the first moment of a landing: the card starts small and tilted, then springs upright.
    @State private var settled = true

    var body: some View {
        face
            .scaleEffect(settled ? 1 : 0.86)
            .rotationEffect(.degrees(settled ? 0 : -4), anchor: .top)
            .shadow(color: .black.opacity(isLanding ? 0.35 : 0), radius: isLanding ? 10 : 0, y: isLanding ? 6 : 0)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(isLanding ? 0.7 : 0), lineWidth: 2))
            .animation(.easeOut(duration: 0.6), value: isLanding)
            .onAppear {
                guard isLanding else { return }
                settled = false
                withAnimation(.bouncy(duration: 0.6, extraBounce: 0.4)) { settled = true }
            }
            .draggable(card.fields.id) {
                // What hangs from the pointer: the card itself, lifted and tilted.
                face
                    .frame(width: 256)
                    .rotationEffect(.degrees(3))
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
                    .padding(18)
            }
            .contextMenu { cardMenu(card, model: model) }
    }

    @State private var isHovered = false
    private var isDone: Bool { model.location(ofCard: card)?.terminal == true }

    private var face: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                Text(card.fields.title.isEmpty ? card.fields.id : card.fields.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // The task's menu, there when the pointer is or the task is selected.
                Menu { cardMenu(card, model: model) } label: {
                    Image(systemName: "ellipsis")
                        .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 22, height: 16).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .opacity(isHovered || isSelected ? 1 : 0)
                .accessibilityLabel("Task menu")
            }
            TaskMetaLine(card: card, priorities: priorities, done: isDone)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(Theme.card))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Theme.stroke), lineWidth: isSelected ? 1.5 : 1)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { model.selectedCard = card }
        // A double-click opens the task in a window of its own. Alongside the single
        // click, not instead of it, so selecting stays immediate.
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            openWindow(id: TaskPanel.windowID, value: card.fields.id)
        })
    }
}

// MARK: - List

private struct ListBoardView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let columns: [Column]

    var body: some View {
        List {
            ForEach(columns) { column in
                Section {
                    if column.lane.isBacklog && !model.loadedBacklogLanes.contains(column.lane.id) {
                        Button {
                            Task { await model.loadBacklogLane(column.lane) }
                        } label: {
                            Label(model.loadingBacklogLane == column.lane.id ? "Loading…" : "Load Backlog",
                                  systemImage: "tray.and.arrow.down")
                        }
                    } else if column.cards.isEmpty {
                        Text("No tasks").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(column.cards) { card in
                            Button { model.selectedCard = card } label: {
                                CardRow(card: card, priorities: model.board?.config.priorities ?? [])
                            }
                            .buttonStyle(.plain)
                            .simultaneousGesture(TapGesture(count: 2).onEnded {
                                openWindow(id: TaskPanel.windowID, value: card.fields.id)
                            })
                            .contextMenu { cardMenu(card, model: model) }
                        }
                        .onMove { indices, newOffset in
                            guard !column.lane.folder.isEmpty, !model.hasActiveFilters else { return }
                            var ids = column.cards.map { $0.fields.id }
                            ids.move(fromOffsets: indices, toOffset: newOffset)
                            Task { await model.reorderCards(in: column.lane, orderedIDs: ids) }
                        }
                    }
                } header: {
                    HStack(spacing: 7) {
                        Circle().fill(laneColor(column.lane, model.board?.config ?? EffectiveConfig()))
                            .frame(width: 8, height: 8)
                        Text(column.lane.name)
                        Text("\(column.cards.count)").foregroundStyle(.secondary)
                        Spacer()
                        if !column.lane.folder.isEmpty {
                            Menu {
                                AddTaskMenuItems(lane: column.lane)
                            } label: { Image(systemName: "plus.circle") } primaryAction: {
                                model.newTaskLane = column.lane
                            }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel("New task in \(column.lane.name)")
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }
}

struct CardRow: View {
    let card: Card
    let priorities: [Priority]

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(card.fields.title.isEmpty ? card.fields.id : card.fields.title)
                    .font(.body).lineLimit(1).truncationMode(.tail)
                if !card.fields.id.isEmpty {
                    Text(card.fields.id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            ForEach(card.fields.tags.prefix(2), id: \.self) { LabelChip(text: $0) }
            TaskMetaLine(card: card, priorities: priorities).fixedSize()
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

// MARK: - Shared card context menu

@MainActor @ViewBuilder
func cardMenu(_ card: Card, model: AppModel) -> some View {
    let config = model.board?.config ?? EffectiveConfig()

    OpenTaskPanelButton(card: card)
    Divider()

    if !config.lanes.isEmpty {
        Menu("Move to", systemImage: "arrow.left.arrow.right") {
            ForEach(config.lanes, id: \.id) { lane in
                menuCheck(lane.name, card.fields.status == lane.status) { Task { await model.moveCard(card, to: lane) } }
            }
        }
    }
    if !config.priorities.isEmpty {
        Menu("Priority", systemImage: "flag") {
            menuCheck("None", card.fields.priority == nil) { Task { await model.setCardField(card, ["priority": nil]) } }
            ForEach(config.priorities, id: \.id) { p in
                menuCheck(p.name ?? p.id, card.fields.priority == p.id) { Task { await model.setCardField(card, ["priority": p.id]) } }
            }
        }
    }
    if !config.users.isEmpty {
        Menu("Assignee", systemImage: "person.crop.circle") {
            menuCheck("Unassigned", card.fields.assignee == nil) { Task { await model.setCardField(card, ["assignee": nil]) } }
            ForEach(config.users, id: \.id) { u in
                menuCheck(u.name ?? u.id, card.fields.assignee == u.id) { Task { await model.setCardField(card, ["assignee": u.id]) } }
            }
        }
    }
    if !config.types.isEmpty {
        Menu("Type", systemImage: "tag") {
            menuCheck("None", card.fields.type == nil) { Task { await model.setCardField(card, ["type": nil]) } }
            ForEach(config.types, id: \.self) { t in
                menuCheck(t, card.fields.type == t) { Task { await model.setCardField(card, ["type": t]) } }
            }
        }
    }
    if !config.epics.isEmpty {
        Menu("Epic", systemImage: "square.stack.3d.up") {
            menuCheck("None", card.fields.epic == nil) { Task { await model.setCardField(card, ["epic": nil]) } }
            ForEach(config.epics, id: \.id) { e in
                menuCheck(e.name ?? e.id, card.fields.epic == e.id) { Task { await model.setCardField(card, ["epic": e.id]) } }
            }
        }
    }

    Divider()
    Button("Duplicate", systemImage: "plus.square.on.square") { Task { await model.duplicateCard(card) } }
    if let url = model.cardWebURL(for: card) {
        Button("Copy Link", systemImage: "link") { Platform.copy(url.absoluteString) }
        Button("Open in Browser", systemImage: "safari") { Platform.open(url) }
    }
    // The .md itself, in whatever app opens Markdown. A repository's file is a downloaded copy.
    Button(model.cardFilesAreLocal ? "Open File" : "Open a Copy of the File", systemImage: "doc.text") {
        Task { if let url = await model.fileURL(for: card) { Platform.open(url) } }
    }
    Button("Copy ID", systemImage: "number") { Platform.copy(card.fields.id) }

    Divider()
    Button("Delete", systemImage: "trash", role: .destructive) { Task { await model.deleteCard(card) } }
}

@ViewBuilder
private func menuCheck(_ text: String, _ selected: Bool, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
        if selected { Label(text, systemImage: "checkmark") } else { Text(text) }
    }
}

// MARK: - Colours

func laneColor(_ lane: Lane, _ config: EffectiveConfig) -> Color {
    if lane.isBacklog { return Color(red: 0.45, green: 0.50, blue: 0.58) }
    if lane.folder.isEmpty { return .gray }
    let palette: [Color] = [
        Color(red: 0.55, green: 0.36, blue: 0.96), Color(red: 0.23, green: 0.51, blue: 0.96),
        Color(red: 0.96, green: 0.62, blue: 0.09), Color(red: 0.91, green: 0.70, blue: 0.05),
        Color(red: 0.13, green: 0.77, blue: 0.37), Color(red: 0.09, green: 0.64, blue: 0.72),
    ]
    let index = config.lanes.firstIndex { $0.id == lane.id } ?? 0
    return palette[index % palette.count]
}

enum PriorityPalette {
    private static let ramp: [Color] = [
        Color(red: 0.90, green: 0.26, blue: 0.21), Color(red: 0.96, green: 0.55, blue: 0.09),
        Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.45, green: 0.50, blue: 0.58),
    ]
    static func color(_ id: String, _ priorities: [Priority]) -> Color? {
        guard let rank = priorities.firstIndex(where: { $0.id == id }) else { return .gray }
        return ramp[min(rank, ramp.count - 1)]
    }
}

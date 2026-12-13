import GitKittieKit
import GitKanbanKit
import GitPontCore
import AppKit
import SwiftUI

/// Top-level flow: restore → connect → a split view with the boards sidebar + board.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if model.isRestoring {
                SplashView()
            } else if model.isDemo {
                NavigationStack { if model.isShowingDocs { DocsScreen() } else { BoardScreen() } }
            } else if !model.hasHome {
                ConnectView()
            } else {
                WorkspaceSplit()
            }
        }
        // Thin, auto-hiding scroll bars on the sidebar, lanes, lists, Home, reviews and docs (GitKittieUI/ThinScrollers.swift).
        .thinScrollers()
        .alert("Turn on instant review notifications?", isPresented: Binding(
            get: { model.shouldOfferReviewPushForAddedRepo },
            set: { if !$0 { model.dismissReviewPushOffer() } }
        )) {
            Button("Turn On") {
                guard let id = model.reviewPushOfferRepoID else { return }
                switch model.instantNotifications[id] {
                case .needsChannel: Task { await model.turnOnInstantNotifications(for: id) }
                case .needsInstall(let url): openURL(url)
                default: break
                }
                model.dismissReviewPushOffer()
            }
            Button("Not Now", role: .cancel) { model.dismissReviewPushOffer() }
        } message: {
            Text("Get a notification as soon as someone asks you to review a task in this repository.")
        }
    }
}

/// Clean splash screen shown while restoring session.
private struct SplashView: View {
    var body: some View {
        VStack(spacing: 20) {
            // The same animated mark and wordmark as the iOS app (TasksMark.swift).
            TasksWordmark()

            ProgressView()
                .controlSize(.small)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.window)
        // No title bar while loading: the screen runs to the top of the window, so the
        // mark sits in the middle of the whole window.
        .ignoresSafeArea()
        .background(TitleBarHider())
    }
}

/// Hides the window's title bar (title text and its background strip) for as long as the
/// view is on screen, and puts back what was there when it leaves.
private struct TitleBarHider: NSViewRepresentable {
    final class Probe: NSView {
        private var saved: (title: NSWindow.TitleVisibility, transparent: Bool, fullSize: Bool)?
        private weak var hiddenWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            restore()
            guard let window else { return }
            saved = (window.titleVisibility, window.titlebarAppearsTransparent, window.styleMask.contains(.fullSizeContentView))
            hiddenWindow = window
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
        }

        func restore() {
            guard let window = hiddenWindow, let saved else { return }
            window.titleVisibility = saved.title
            window.titlebarAppearsTransparent = saved.transparent
            if !saved.fullSize { window.styleMask.remove(.fullSizeContentView) }
            hiddenWindow = nil
            self.saved = nil
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.restore() }
}


/// "N queued for sync" in the sidebar's bar, once a change has waited more than 30 seconds: changes are sent in
/// batches a few seconds after the last edit, so a shorter wait is normal and showing it would only flicker.
private extension View {
    /// A control that floats over the sidebar on its own: material, a hairline and a soft
    /// shadow, in `shape` (GITKITTIE-197).
    func floatingControl<S: Shape>(_ shape: S) -> some View {
        background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Theme.bar.opacity(0.82))
            }
        }
        .overlay(shape.stroke(Theme.stroke, lineWidth: 1))
        .contentShape(shape)
        .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
    }
}

private struct QueuedSyncLine: View {
    @Environment(AppModel.self) private var model
    private static let patience: TimeInterval = 30

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let waiting = model.syncItems.filter { $0.state != .failed }
            if let oldest = waiting.map(\.createdAt).min(), context.date.timeIntervalSince(oldest) > Self.patience {
                Label(model.isSyncing ? "Sending queued changes…" : "\(waiting.count) queued for sync",
                      systemImage: model.isSyncing ? "arrow.triangle.2.circlepath" : "clock")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 3)
                    .accessibilityIdentifier("queuedForSync")
            }
        }
    }
}

/// The connected working screen: a sidebar of added repos + their boards, and the
/// selected board in the detail pane.
private struct WorkspaceSplit: View {
    @Environment(AppModel.self) private var model
    @State private var showAdd = false
    @State private var showNewBoard = false
    @State private var showAddServer = false
    @State private var showConnect = false
    @State private var serverAddress = ""
    @State private var isCheckingServer = false
    @State private var browseRepo: AddedRepo?
    @State private var storageRepo: AddedRepo?
    @State private var showAgentAccess = false
    @State private var showNotificationSettings = false
    @State private var updates = AppUpdates()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow


    private func openFolder() {
        guard let url = pickFolder() else { return }
        do { browseRepo = try model.addLocalFolder(url) } catch { model.errorMessage = error.localizedDescription }
    }

    private var selectionKey: String? { model.activeRepo.map { "\($0.id)|\(model.activeBoardFolder ?? "")" } }

    private let smartLists = AllTasksFilterState.shared
    private static let reviewsKey = "@reviews"
    private static let allKey = "@all"
    private static let updatesKey = "@updates"
    /// Repositories folded shut in the sidebar, by id.
    @AppStorage("sidebarFoldedRepos") private var foldedRepos = ""

    private func isFolded(_ repo: AddedRepo) -> Bool { foldedRepos.split(separator: "\n").contains(Substring(repo.id)) }
    private func toggleFolded(_ repo: AddedRepo) {
        var ids = foldedRepos.split(separator: "\n").map(String.init)
        if let index = ids.firstIndex(of: repo.id) { ids.remove(at: index) } else { ids.append(repo.id) }
        withAnimation(.snappy(duration: 0.25)) { foldedRepos = ids.joined(separator: "\n") }
    }

    /// A top row of the sidebar: icon, name, count. A button like Terminal's rows, filled when it is the open screen.
    private func topRow(_ title: String, _ symbol: String, tint: Color, count: Int, key: String) -> some View {
        SidebarRow(selected: selectedKeys.contains(key), tint: tint, action: { select(key) }) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(tint).frame(width: 20)
                // The name keeps its room: the count gives way, the name never shows an ellipsis at the standard width.
                Text(title).font(.body.weight(.medium)).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 4)
                if count > 0 { CountBadge(count: count) }
            }
        }
    }

    /// Parts of the open board, as rows under it: the board's key, this, and the part.
    private static let partMark = "\u{1F}"

    /// The open board's review requests, when it has any.
    private func reviews(of key: String) -> BoardReviews? {
        model.reviewInbox.first { $0.id == key && !$0.requests.isEmpty }
    }

    /// A board that holds more than tasks shows what it holds as rows under its name.
    private func hasParts(_ key: String) -> Bool {
        key == selectionKey && (model.hasDocs || model.isShowingDocs || reviews(of: key) != nil || !model.products.isEmpty)
    }

    /// Which board shows its parts, and which: what the sidebar animates on.
    private var openParts: String {
        guard let key = selectionKey, hasParts(key) else { return "" }
        return "\(key)|\(reviews(of: key) != nil)|\(model.products.map(\.id).joined(separator: ","))"
    }

    @ViewBuilder private func partRow(_ title: String, _ symbol: String, key: String, part: String, count: Int = 0) -> some View {
        let tag = key + Self.partMark + part
        SidebarRow(selected: selectedKeys.contains(tag), tint: boardTint(key), indent: Self.childIndent, action: { select(tag) }) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20)
                Text(title).font(.body).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 4)
                if count > 0 {
                    CountBadge(count: count, color: .orange).accessibilityLabel("\(count) waiting")
                }
            }
        }
        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity))
        .contextMenu { if let (repo, board) = board(for: key) { boardMenu(repo, board) } }
        .accessibilityIdentifier("sidebarPart-\(part)")
    }

    /// Where a board's rows start, and where the rows under a board start: right of the board's icon, as Terminal's folder children.
    private static let boardIndent: CGFloat = 0
    private static let childIndent: CGFloat = 16
    private static let grandchildIndent: CGFloat = 32

    /// The colour a board's rows are filled with when selected: the board's own, else the accent.
    private func boardTint(_ key: String) -> Color {
        board(for: key).map { Color(boardColor: $0.1.color) } ?? Theme.accent
    }

    /// A board's row and, once it shows its parts, the rows under it.
    @ViewBuilder private func boardRows(_ repo: AddedRepo, _ board: SelectedBoard) -> some View {
        let key = "\(repo.id)|\(board.folder)"
        // With its parts showing, the part is the selection and the board keeps a lighter fill.
        SidebarRow(selected: selectedKeys.contains(key), dimmed: hasParts(key), tint: Color(boardColor: board.color),
                   indent: Self.boardIndent, action: { select(key) }) {
            HStack(spacing: 10) {
                Image(systemName: board.icon ?? BoardAppearance.defaultIcon)
                    .foregroundStyle(Color(boardColor: board.color))
                    .frame(width: 20)
                Text(board.name)
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if model.isLoadingBoard, model.activeRepo?.id == repo.id, model.activeBoardFolder == board.folder {
                    ProgressView().controlSize(.small)
                } else if let changed = model.boardSummary(repo, board.folder)?.changed, changed > 0 {
                    // Cards that are new or moved lane since this board was last opened.
                    CountBadge(count: changed, color: Color(boardColor: board.color))
                        .accessibilityLabel("\(changed) updated")
                }
            }
        }
        .contextMenu { boardMenu(repo, board) }
        if hasParts(key) {
            partRow("Tasks", "rectangle.split.3x1", key: key, part: "tasks")
            // The board's products: each shows only its own tasks.
            ForEach(model.products) { product in
                let tag = key + Self.partMark + "product:" + product.id
                SidebarRow(selected: selectedKeys.contains(tag), tint: Color(boardColor: product.color ?? board.color),
                           indent: Self.grandchildIndent, action: { select(tag) }) {
                    HStack(spacing: 10) {
                        Image(systemName: product.icon ?? "shippingbox")
                            .foregroundStyle(Color(boardColor: product.color ?? board.color)).frame(width: 20)
                        Text(product.name).font(.body).lineLimit(1)
                        Spacer(minLength: 4)
                        CountBadge(count: model.taskCount(of: product))
                    }
                }
                .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity))
                .accessibilityIdentifier("sidebarProduct-\(product.id)")
            }
            if let waiting = reviews(of: key) {
                partRow("Reviews", "checkmark.seal", key: key, part: "reviews", count: waiting.pending)
            }
            // Always there once a board shows its parts, so the
            // first page has somewhere to be written.
            partRow("Docs", "doc.text", key: key, part: "docs")
        }
    }

    /// A board's right-click menu, on its row and on the rows of its parts below it.
    @ViewBuilder private func boardMenu(_ repo: AddedRepo, _ board: SelectedBoard) -> some View {
        Button("New Docs Page…", systemImage: "doc.badge.plus") {
            Task {
                model.isShowingReviews = false
                if selectionKey != "\(repo.id)|\(board.folder)" { await model.openBoard(repo, folder: board.folder) }
                model.isShowingDocs = true
            }
        }
        Button("Open", systemImage: "square.stack.3d.up") {
            model.isShowingReviews = false
            Task { await model.openBoard(repo, folder: board.folder) }
        }
        Button("Reload", systemImage: "arrow.clockwise") {
            model.isShowingReviews = false
            Task { await model.openBoard(repo, folder: board.folder) }
        }
        Button("Board Settings…", systemImage: "gearshape") {
            // The settings are the open board's: open it, then its settings.
            Task {
                model.isShowingReviews = false
                model.isShowingDocs = false
                if selectionKey != "\(repo.id)|\(board.folder)" { await model.openBoard(repo, folder: board.folder) }
                model.wantsProjectSettings = true
            }
        }
        Divider()
        Button(board.isFavorite ? "Remove from Favorites" : "Add to Favorites",
               systemImage: board.isFavorite ? "star.slash" : "star") {
            model.setFavorite(board, in: repo, !board.isFavorite)
        }
        Divider()
        Button("Browse Boards…", systemImage: "square.grid.2x2") { browseRepo = repo }
        if model.supportsFileStorage(repo) {
            Button("File Storage…", systemImage: "externaldrive") { storageRepo = repo }
        }
        Divider()
        Button("Remove from Sidebar", systemImage: "minus.circle", role: .destructive) {
            if model.activeRepo?.id == repo.id, model.activeBoardFolder == board.folder { model.closeRepo() }
            model.removeBoard(board, from: repo)
        }
                
    }

    /// The board a sidebar key ("repoID|folder", or a part of it) belongs to.
    private func board(for key: String) -> (AddedRepo, SelectedBoard)? {
        let boardKey = key.range(of: Self.partMark).map { String(key[..<$0.lowerBound]) } ?? key
        guard let sep = boardKey.range(of: "|"),
              let repo = model.addedRepos.first(where: { $0.id == String(boardKey[..<sep.lowerBound]) }),
              let board = repo.boards.first(where: { $0.folder == String(boardKey[sep.upperBound...]) }) else { return nil }
        return (repo, board)
    }

    /// Sidebar selection: the open board ("repoID|folder") together with the part of it that
    /// is shown (its Tasks, Docs, Reviews or a product) — both rows stay selected — or All
    /// Tasks, or Reviews across boards.
    private var selectedKeys: Set<String> {
        if model.isShowingAgentUpdates { return [Self.updatesKey] }
        if model.isShowingAllTasks { return [Self.allKey] }
        guard let board = selectionKey else { return model.isShowingReviews ? [Self.reviewsKey] : [] }
        if model.isShowingReviews {
            return model.reviewsFocusBoard == board && hasParts(board) ? [board, board + Self.partMark + "reviews"] : [Self.reviewsKey]
        }
        if model.isShowingDocs { return [board, board + Self.partMark + "docs"] }
        guard hasParts(board) else { return [board] }
        if let product = model.filterProduct { return [board, board + Self.partMark + "product:" + product] }
        return [board, board + Self.partMark + "tasks"]
    }

    private func select(_ key: String) {
        if key == Self.updatesKey { model.isShowingAgentUpdates = true; model.isShowingAllTasks = false; model.isShowingReviews = false; model.isShowingDocs = false; return }
        model.isShowingAgentUpdates = false
        if key == Self.allKey { model.isShowingReviews = false; model.isShowingDocs = false; model.isShowingAllTasks = true; return }
        model.isShowingAllTasks = false
        if key == Self.reviewsKey { model.reviewsFocusBoard = nil; model.isShowingDocs = false; model.isShowingReviews = true; return }
        // A part of the open board: the board stays, what is shown changes.
        if let mark = key.range(of: Self.partMark) {
            let board = String(key[..<mark.lowerBound])
            let part = String(key[mark.upperBound...])
            switch part {
            case "reviews": model.isShowingDocs = false; model.reviewsFocusBoard = board; model.isShowingReviews = true
            case "docs": model.isShowingReviews = false; model.isShowingDocs = true
            default:
                // All tasks, or the tasks of one product.
                model.isShowingReviews = false
                model.isShowingDocs = false
                model.filterProduct = part.hasPrefix("product:") ? String(part.dropFirst("product:".count)) : nil
            }
            return
        }
        model.isShowingReviews = false
        model.isShowingDocs = false
        // The open board itself: back to all of its tasks, without loading it again.
        if key == selectionKey {
            model.filterProduct = nil
            return
        }
        guard let sep = key.range(of: "|") else { return }
        let repoID = String(key[..<sep.lowerBound])
        let folder = String(key[sep.upperBound...])
        if let repo = model.addedRepos.first(where: { $0.id == repoID }) {
            Task { await model.openBoard(repo, folder: folder) }
        }
    }

    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    /// A repository or folder as a row that folds its boards away.
    private func repoHeader(_ repo: AddedRepo) -> some View {
        SidebarRow(selected: false, action: { toggleFolded(repo) }) {
            HStack(spacing: 10) {
                Image(systemName: repo.symbolName).foregroundStyle(.secondary).frame(width: 20)
                Text(repo.displayName).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isFolded(repo) ? -90 : 0))
            }
        }
        .accessibilityLabel("\(repo.displayName), \(isFolded(repo) ? "folded" : "open")")
        .contextMenu {
            Button("Browse Boards…", systemImage: "square.grid.2x2") { browseRepo = repo }
            if model.supportsFileStorage(repo) {
                Button("File Storage…", systemImage: "externaldrive") { storageRepo = repo }
            }
            Divider()
            Button(repo.kind.isFolder ? "Remove Folder" : "Remove Repository", systemImage: "trash", role: .destructive) { model.removeAddedRepo(repo) }
        }
    }

    /// Under the list: what to add on the left, the app's settings on the right.
    private var footer: some View {
        HStack {
            Menu {
                if model.selectedProject != nil, !model.isShowingAllTasks {
                    Button("New Project…", systemImage: "plus.rectangle.on.folder") {
                        model.isShowingReviews = false; model.isShowingDocs = false
                        model.wantsNewProject = true
                    }
                    Divider()
                }
                if model.isConnected {
                    Button("Create a New Board…", systemImage: "plus.square") { showNewBoard = true }
                    Button("Add Repository…", systemImage: "book.closed") { showAdd = true }
                }
                Button("Open a Folder…", systemImage: "folder") { openFolder() }
                Button("Add Folder Server…", systemImage: "server.rack") { showAddServer = true }
                if !model.addedRepos.isEmpty {
                    Divider()
                    // More boards from something that is already in the sidebar.
                    if model.addedRepos.count == 1, let only = model.addedRepos.first {
                        Button("Add Board from \(only.displayName)…", systemImage: "square.stack.3d.up") { browseRepo = only }
                    } else {
                        Menu("Add Board from", systemImage: "square.stack.3d.up") {
                            ForEach(model.addedRepos) { repo in
                                Button(repo.displayName, systemImage: repo.symbolName) { browseRepo = repo }
                            }
                        }
                    }
                }
            } label: {
                Label("New", systemImage: "plus")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .floatingControl(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("New project, board, repository or folder")
            .accessibilityLabel("New")
            .accessibilityIdentifier("sidebarNew")
            Spacer()
            Menu {
                if model.selectedProject != nil {
                    Button("Board Settings…", systemImage: "gearshape") {
                        model.isShowingReviews = false; model.isShowingDocs = false; model.isShowingAllTasks = false
                        model.wantsProjectSettings = true
                    }
                    Button("Live Updates…", systemImage: "dot.radiowaves.left.and.right") {
                        model.isShowingReviews = false; model.isShowingDocs = false; model.isShowingAllTasks = false
                        model.wantsLiveUpdates = true
                    }
                    Divider()
                }
                Button("Agent Access…", systemImage: "point.3.connected.trianglepath.dotted") { showAgentAccess = true }
                Button("Notifications…", systemImage: "bell") { showNotificationSettings = true }
                Divider()
                if let login = model.connection?.login {
                    Text("Signed in as \(login)")
                    Button("Sign Out", role: .destructive) { model.signOut() }
                } else {
                    Button("Connect a Git Provider…") { showConnect = true }
                }
            } label: {
                Image(systemName: "gearshape").font(.callout.weight(.medium))
                    .foregroundStyle(.tint)
                    .frame(width: 30, height: 30)
                    .floatingControl(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Settings")
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("sidebarSettings")
        }
        .foregroundStyle(.secondary)
    }

    /// A change the provider refused, and changes that have waited a while to be sent: lines in the sidebar's bar.
    @ViewBuilder private var sidebarStatus: some View {
        if let message = model.providerAPIWarning {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .accessibilityIdentifier("providerAPIWarning")
        }
        QueuedSyncLine()
    }

    /// The rows in the order the sidebar shows them, for the arrow keys.
    private var visibleKeys: [String] {
        var keys = [Self.allKey, Self.updatesKey, Self.reviewsKey]
        func add(_ repo: AddedRepo, _ board: SelectedBoard) {
            let key = "\(repo.id)|\(board.folder)"
            keys.append(key)
            guard hasParts(key) else { return }
            keys.append(key + Self.partMark + "tasks")
            keys += model.products.map { key + Self.partMark + "product:" + $0.id }
            if reviews(of: key) != nil { keys.append(key + Self.partMark + "reviews") }
            keys.append(key + Self.partMark + "docs")
        }
        for favorite in model.favoriteBoards { add(favorite.repo, favorite.board) }
        for repo in model.addedRepos where !isFolded(repo) {
            for board in model.unpinnedBoards(of: repo) { add(repo, board) }
        }
        return keys
    }

    /// Up and down arrows step the open screen through the rows, as the list's own selection did.
    private func moveSelection(_ direction: MoveCommandDirection) {
        let step: Int
        switch direction {
        case .up: step = -1
        case .down: step = 1
        default: return
        }
        let keys = visibleKeys
        let selected = selectedKeys
        let current = keys.lastIndex { selected.contains($0) }
        let next = current.map { $0 + step } ?? (step > 0 ? 0 : keys.count - 1)
        guard keys.indices.contains(next) else { return }
        select(keys[next])
    }

    /// The screen beside the sidebar.
    @ViewBuilder private var detail: some View {
        if model.isShowingAllTasks {
            AllTasksScreen()
        } else if model.isShowingAgentUpdates {
            AgentUpdatesView()
        } else if model.isShowingReviews {
            ReviewsScreen()
                .reviewCompletion { model.isShowingReviews = false }
        } else if model.isShowingDocs, model.activeRepo != nil {
            NavigationStack { DocsScreen() }
        } else if model.activeRepo != nil {
            BoardScreen()
        } else {
            VStack(spacing: 14) {
                Image("GitKanbanLines")
                    .resizable().scaledToFit().frame(width: 104)
                    .foregroundStyle(.tertiary)
                Text("Select a board").font(.title2.bold())
                Text("Choose a board from the sidebar, or add a repository.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.window)
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            // Rows are buttons that select themselves (see `SidebarRow`), so the list keeps no selection of
            // its own: its grey highlight is what Terminal's sidebar avoids.
            List {
                Section {
                    topRow("All Tasks", "tray.full", tint: Theme.accent, count: model.allTasksCount, key: Self.allKey)
                        .accessibilityIdentifier("sidebarAllTasks")
                    // Saved filters ("smart lists"), kept on this device.
                    ForEach(smartLists.saved) { saved in
                        SidebarRow(selected: model.isShowingAllTasks && smartLists.activeSaved?.id == saved.id, tint: Theme.accent,
                                   indent: Self.childIndent, action: {
                            smartLists.apply(saved)
                            UserDefaults.standard.set("boards", forKey: "tasks.allTasks.mode")
                            select(Self.allKey)
                        }) {
                            HStack(spacing: 10) {
                                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).frame(width: 20)
                                Text(saved.name).font(.body).lineLimit(1)
                                Spacer(minLength: 4)
                            }
                        }
                        .contextMenu { Button("Delete Smart List", role: .destructive) { smartLists.delete(saved.id) } }
                        .accessibilityIdentifier("sidebarSmartList")
                    }
                    topRow("Updates", "bubble.left.and.bubble.right", tint: Theme.accent, count: model.unseenUpdateCount, key: Self.updatesKey)
                        .accessibilityIdentifier("sidebarUpdates")
                    // Every board's review requests in one place.
                    topRow("Reviews", model.pendingReviewTotal > 0 ? "checkmark.seal.fill" : "checkmark.seal",
                           tint: .orange, count: model.pendingReviewTotal, key: Self.reviewsKey)
                        .accessibilityIdentifier("sidebarReviews")
                }
                // Pinned boards, across every repository (GITKITTIE-153).
                if !model.favoriteBoards.isEmpty {
                    Section("Favorites") {
                        ForEach(model.favoriteBoards) { favorite in boardRows(favorite.repo, favorite.board) }
                    }
                    .accessibilityIdentifier("sidebarFavorites")
                }
                Section("Projects") {
                ForEach(model.addedRepos) { repo in
                        repoHeader(repo)
                        if isFolded(repo) {
                        } else if repo.boards.isEmpty {
                            SidebarRow(selected: false, indent: Self.boardIndent, action: { browseRepo = repo }) {
                                Text("Browse boards…")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(model.unpinnedBoards(of: repo)) { board in boardRows(repo, board) }
                        }
                }
                }
            }
            .listStyle(.sidebar)
            .thinScrollers()
            .scrollContentBackground(.hidden)
            // Terminal's sidebar is its plain surface, with no tint of the open board.
            .background(Theme.sidebar.ignoresSafeArea())
            .onMoveCommand(perform: moveSelection)
            // The rows under a board slide open and closed; they do not jump in.
            .animation(.snappy(duration: 0.28), value: openParts)
            .overlay {
                if model.addedRepos.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.largeTitle)
                            .foregroundStyle(.tertiary)
                        Text("No Boards")
                            .font(.headline)
                        Text("Add a repository or open a folder to get started.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if model.isConnected {
                            Button("Create a New Board") { showNewBoard = true }
                                .buttonStyle(.borderedProminent)
                            Button("Add Repository") { showAdd = true }
                                .buttonStyle(.bordered)
                        }
                        Button("Open a Folder…") { openFolder() }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    // A board that appeared in a repository you already have: add it, or not.
                    ForEach(model.boardSuggestions) { suggestion in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("New board: \(suggestion.name)").font(.callout.weight(.semibold))
                            Text("In \(suggestion.repoName). Add it to the sidebar?").font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Add") { model.addSuggestedBoard(suggestion) }.buttonStyle(.borderedProminent).controlSize(.small)
                                Button("Not Now") { model.dismissBoardSuggestion(suggestion) }.controlSize(.small)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.stroke))
                        .padding(.horizontal, 10).padding(.bottom, 6)
                    }
                    // A newer Tasks in the App Store: Update opens its page there.
                    if updates.offer != nil {
                        UpdateAvailableNotice(updates: updates).padding(.horizontal, 10).padding(.bottom, 6)
                    }
                    // What needs saying (no API budget, changes queued) and, under it, two buttons
                    // floating on the sidebar: New on the left, the round settings button on the
                    // right (GITKITTIE-197). The status rows take no room while they are empty.
                    VStack(alignment: .leading, spacing: 0) {
                        sidebarStatus
                    }
                    .padding(.horizontal, 16)
                    footer
                        .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 12)
                }
            }
            .toolbar(removing: .sidebarToggle)
            // As Terminal: the sidebar's top row holds only a small monochrome glyph beside the traffic lights.
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    TasksMark(animated: false).frame(width: 18, height: 18).foregroundStyle(.secondary)
                        .accessibilityLabel("Tasks")
                }
                .tasksToolbarSurface()
            }
            // Last in the column: placed before the overlay, inset and toolbar above it, SwiftUI never
            // applied it and the column stayed at its narrowest (176 pt), cutting "All Tasks" and "Reviews".
            .navigationSplitViewColumnWidth(min: 196, ideal: 204)
        } detail: {
            detail
                // A change that could not be sent shows under every screen, with what can be done about it.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        SyncFailuresBanner()
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        // The toggle sits first in the detail's title row, followed by the screen's name (its navigationTitle).
        .toolbar {
            ToolbarItem(placement: .navigation) { sidebarToggle }
                .tasksToolbarSurface()
        }
        .checksForAppUpdates(updates)
        // Reviews on every board: on launch, whenever the app comes forward, and when a
        // board is added or removed.
        .task(id: "\(scenePhase == .active)\n\(model.reviewInboxKey)") { if scenePhase == .active { await model.loadReviewInbox() } }
        // A board opened from anywhere else (the + menu, the board picker) takes the place of Reviews.
        .onChange(of: selectionKey) { _, _ in model.isShowingReviews = false; model.isShowingDocs = false; model.isShowingAllTasks = false }
        // The open board's pages decide whether it shows a Docs row.
        .task(id: selectionKey) { await model.loadDocs() }
        // `GITKANBAN_PANEL=<id>` — open that task in its own window, for screenshots.
        .task {
            guard let id = ProcessInfo.processInfo.environment["GITKANBAN_PANEL"] else { return }
            for _ in 0..<40 where model.card(withID: id) == nil { try? await Task.sleep(for: .milliseconds(250)) }
            openWindow(id: TaskPanel.windowID, value: id)
        }
        .sheet(isPresented: $showAgentAccess) { AgentAccessSheet().environment(model).thinScrollers() }
        .sheet(isPresented: Binding(get: { model.isShowingCommandBar }, set: { model.isShowingCommandBar = $0 })) { CommandBarView().environment(model).thinScrollers() }
        // Three-finger (or two-finger, as set in System Settings) swipe between boards.
        .background(BoardSwipeMonitor { direction in
            Task {
                guard let next = model.neighbourBoard(direction) else { return }
                await model.showBoard(next.repo, next.board)
            }
        })
        .sheet(isPresented: $showNotificationSettings) { NotificationSettingsSheet().environment(model).thinScrollers() }
        // A tapped notification about reviews opens them.
        .onChange(of: model.wantsReviews, initial: true) { _, wants in
            if wants { model.wantsReviews = false; model.reviewsFocusBoard = nil; model.isShowingReviews = true }
        }
        // The regular news check is the app delegate's single timer, which also runs with no window.
        // What changed on each board since it was last opened (the sidebar badges), and
        // each board's icon and colour: on launch, and again whenever the app comes forward.
        .task(id: scenePhase) {
            if scenePhase == .active {
                await model.refreshBoardSummaries()
                await model.refreshBoardSuggestions()
            }
        }
        .sheet(isPresented: Binding(get: { model.isChoosingBoardForNewTask }, set: { model.isChoosingBoardForNewTask = $0 })) {
            NewTaskBoardPicker().environment(model).thinScrollers()
        }
        .sheet(isPresented: $showAdd) { NavigationStack { AddRepoView() }.environment(model).frame(minWidth: 460, minHeight: 480) }
        .sheet(isPresented: $showNewBoard) { NewBoardSheet().environment(model).frame(minWidth: 480, minHeight: 520).thinScrollers() }
        .sheet(item: $browseRepo) { repo in NavigationStack { BoardPickerView(repo: repo) }.environment(model).frame(minWidth: 460, minHeight: 480) }
        .sheet(item: $storageRepo) { repo in NavigationStack { StorageSettingsSheet(repo: repo) }.environment(model).frame(minWidth: 520, minHeight: 620) }
        .sheet(isPresented: $showConnect) {
            ConnectView()
                .environment(model)
                .frame(minWidth: 460, minHeight: 560)
                .onChange(of: model.isConnected) { _, connected in if connected { showConnect = false } }
        }
        .sheet(isPresented: $showAddServer) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Add Folder Server").font(.headline)
                DiscoveredServerList { added in
                    showAddServer = false
                    browseRepo = added
                }
                Text("Or enter an address, e.g. a Mac's Tailscale name.")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("my-mac.tailnet.ts.net", text: $serverAddress)
                    .textFieldStyle(.roundedBorder)
                if let error = model.errorMessage {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { showAddServer = false }
                    Button("Connect") {
                        isCheckingServer = true
                        Task {
                            defer { isCheckingServer = false }
                            if let added = await model.addFolderServer(serverAddress) {
                                showAddServer = false
                                browseRepo = added
                            }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isCheckingServer || serverAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 420)
        }
    }

    private var sidebarToggle: some View {
        let isHidden = columnVisibility == .detailOnly
        let title = isHidden ? "Show sidebar" : "Hide sidebar"
        return Button {
            columnVisibility = isHidden ? .all : .detailOnly
        } label: {
            Image(systemName: "sidebar.left")
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

/// Folder servers announced on the local network, each one click away.
struct DiscoveredServerList: View {
    @Environment(AppModel.self) private var model
    var onAdded: (AddedRepo) -> Void
    @State private var browser = FolderServerBrowser()
    @State private var connecting: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if browser.servers.isEmpty {
                HStack(spacing: 8) {
                    if browser.problem == nil { ProgressView().controlSize(.small) }
                    Text(browser.problem ?? "Looking for servers on this network…")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            ForEach(browser.servers) { server in
                Button { connect(server) } label: {
                    HStack {
                        Image(systemName: "server.rack")
                        VStack(alignment: .leading) {
                            Text(server.name)
                            Text(server.url.flatMap { URL(string: $0)?.host } ?? "No address yet. Turn on Tailscale on that Mac.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if connecting == server.id {
                            ProgressView().controlSize(.small)
                        } else if model.addedServer(for: server) != nil {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(connecting != nil || server.url == nil)
            }
        }
        .padding(.vertical, 4)
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }

    private func connect(_ server: DiscoveredServer) {
        connecting = server.id
        Task {
            defer { connecting = nil }
            if let added = await model.addDiscoveredServer(server) { onAdded(added) }
        }
    }
}

/// A folder picker for opening a plain folder as a board source.
@MainActor
func pickFolder() -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Open"
    panel.message = "Choose a folder of boards. GitKanban reads and writes its files and does no git."
    return panel.runModal() == .OK ? panel.url : nil
}

/// Clean splash/connect screen with minimal, luxurious design.
private struct ConnectView: View {
    @Environment(AppModel.self) private var model

    @State private var choice: ProviderChoice = .github
    @State private var serverURL = ""
    @State private var token = ""
    @State private var showTokenField = false
    @State private var webSignIn = WebSignInSession()

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            // Logo and title
            VStack(spacing: 16) {
                Image("GitKanbanLines")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 80, height: 80)
                    .foregroundStyle(.primary.opacity(0.8))

                VStack(spacing: 6) {
                    Text("Tasks")
                        .font(.largeTitle.weight(.semibold))
                    Text("Your kanban board is a git repo.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            // Actions
            if let device = model.deviceAuth {
                deviceCodeView(device)
            } else {
                VStack(spacing: 16) {
                    // GitHub is the primary first-run path.
                    Button {
                        Task { await model.startGitHubOAuth() }
                    } label: {
                        HStack {
                            Image(systemName: "person.badge.key.fill")
                            Text("Sign in with GitHub")
                            if model.isConnecting && model.deviceAuth == nil {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.isConnecting)

                    // Token / other providers - collapsed by default
                    if showTokenField {
                        VStack(spacing: 12) {
                            Picker("Provider", selection: $choice) {
                                ForEach(ProviderChoice.allCases) { Text($0.title).tag($0) }
                            }
                            .pickerStyle(.segmented)

                            if choice.needsServerURL {
                                TextField("Server URL (e.g. git.acme.com)", text: $serverURL)
                                    .textFieldStyle(.roundedBorder)
                            }

                            SecureField("Personal access token", text: $token)
                                .textFieldStyle(.roundedBorder)

                            Button {
                                Task { await model.connect(choice: choice, serverURL: serverURL, token: token) }
                            } label: {
                                HStack {
                                    Text("Connect")
                                    if model.isConnecting { ProgressView().controlSize(.small) }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.isConnecting || token.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        .padding(.top, 8)
                    } else {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { showTokenField = true }
                        } label: {
                                Text("Other Git provider…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        if let url = pickFolder() {
                            Task { await model.createLocalBoard(in: url, boardName: "My Tasks", laneStyle: .simple) }
                        }
                    } label: {
                        Text("Start without an account")
                            .font(.callout)
                    }
                    .buttonStyle(.plain)

                    Button("Try the Demo") { Task { await model.loadDemo() } }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 320)
            }

            Spacer()

            // Error message
            if let error = model.errorMessage {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding()
            }

            // Footer
            Text("No data leaves your device without your permission.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.window)
        .onChange(of: model.deviceAuth?.userCode) { _, code in
            if let code, let device = model.deviceAuth {
                Platform.copy(code)
                webSignIn.present(device.verificationURI)
            } else {
                webSignIn.close()
            }
        }
    }

    private func deviceCodeView(_ device: GitOAuthDeviceSession) -> some View {
        VStack(spacing: 20) {
            Text("Enter this code on GitHub")
                .font(.headline)

            Text(device.userCode)
                .font(.system(size: 36, weight: .bold, design: .monospaced))
                .tracking(4)
                .textSelection(.enabled)
                .padding(.vertical, 16)
                .padding(.horizontal, 32)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 16) {
                Button { Platform.copy(device.userCode) } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)

                Text("GitHub is open in the sign-in sheet. Paste the copied code there.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for authorization…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            Button("Cancel") { model.cancelOAuth() }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: 360)
    }
}

/// Home: added repos, each showing the boards you picked. Add a repo, browse it, open a board.
private struct AddRepoView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var picked: AddedRepo?
    @State private var removePickedOnCancel = false

    private var available: [GitRepository] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return model.repos }
        return model.repos.filter { model.fullName($0).lowercased().contains(q) }
    }

    var body: some View {
        Group {
            if model.isLoadingRepos && model.repos.isEmpty {
                ProgressView("Loading repositories…")
            } else {
                List(available, id: \.reference) { repo in
                    Button {
                        removePickedOnCancel = !model.addedRepos.contains { $0.fullName == model.fullName(repo) }
                        picked = model.addRepo(repo)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: repo.isPrivate ? "lock.fill" : "book.closed").foregroundStyle(.secondary)
                            Text(model.fullName(repo)).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .searchable(text: $query, prompt: "Filter repositories")
            }
        }
        .navigationTitle("Add Repository")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .automatic) { Button { Task { await model.loadRepos() } } label: { Image(systemName: "arrow.clockwise") }.help("Refresh repositories") }
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .task { await model.loadRepos() }
        .navigationDestination(item: $picked) { repo in
            BoardPickerView(repo: repo, onDone: { dismiss() }, removeOnCancel: removePickedOnCancel)
        }
    }
}

/// Choose a repo's boards. A repo that already has boards opens on the folders next to
/// them (the other projects of the same workspace), each one a checkbox away; the whole
/// folder tree is still there to browse for anything else.
private struct BoardPickerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let repo: AddedRepo
    var onDone: (() -> Void)? = nil
    var removeOnCancel: Bool = false

    @State private var selected: [String: String] = [:]
    @State private var didCommit = false
    /// The folders next to the boards the repo already has, per parent folder.
    @State private var siblings: [(parent: String, folders: [BoardFileEntry])]?
    @State private var filter = ""

    /// The folders the current boards live in ("Tasks" for "Tasks/Arvik").
    private var parents: [String] {
        Set(repo.boards.compactMap { board -> String? in
            guard let slash = board.folder.lastIndex(of: "/") else { return board.folder.isEmpty ? nil : "" }
            return String(board.folder[..<slash])
        }).sorted()
    }

    private func commit() {
        let boards = selected.map { SelectedBoard(folder: $0.key, name: $0.value) }
        model.setBoards(boards, for: repo.id)
        didCommit = true
        if let onDone { onDone() } else { dismiss() }
    }

    private func matches(_ entry: BoardFileEntry) -> Bool {
        let query = filter.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || entry.name.localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        Group {
            if parents.isEmpty {
                FolderLevel(repo: repo, path: "", title: repo.name, selected: $selected, commit: commit)
            } else {
                quickPicker
            }
        }
        .onAppear {
            if selected.isEmpty {
                selected = Dictionary(uniqueKeysWithValues: repo.boards.map { ($0.folder, $0.name) })
            }
        }
        .onDisappear { if !didCommit && removeOnCancel { model.removeAddedRepo(repo) } }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }

    private var quickPicker: some View {
        List {
            if let siblings {
                ForEach(siblings, id: \.parent) { group in
                    let shown = group.folders.filter(matches)
                    let missing = shown.filter { selected[$0.path] == nil }
                    Section {
                        if shown.isEmpty {
                            Text(group.folders.isEmpty ? "No folders" : "No folder matches \"\(filter)\"").foregroundStyle(.secondary)
                        }
                        // What is not a board yet comes first: that is what you came to add.
                        ForEach(missing + shown.filter { selected[$0.path] != nil }, id: \.path) { entry in
                            Toggle(isOn: Binding(
                                get: { selected[entry.path] != nil },
                                set: { selected[entry.path] = $0 ? entry.name : nil }
                            )) {
                                HStack(spacing: 8) {
                                    Image(systemName: "square.stack.3d.up.fill").font(.caption).foregroundStyle(.tint)
                                    Text(entry.name)
                                    if !repo.boards.contains(where: { $0.folder == entry.path }) {
                                        Text("not added").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    } header: {
                        HStack {
                            Text(group.parent.isEmpty ? repo.name : group.parent)
                            Spacer()
                            if !missing.isEmpty {
                                Button("Add All \(missing.count)") {
                                    for entry in missing { selected[entry.path] = entry.name }
                                }
                                .font(.caption).buttonStyle(.plain).foregroundStyle(.tint)
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for boards…").foregroundStyle(.secondary) }
            }
            Section {
                NavigationLink {
                    FolderLevel(repo: repo, path: "", title: repo.name, selected: $selected, commit: commit)
                        .environment(model)
                } label: {
                    Label("Browse All Folders…", systemImage: "folder")
                }
            }
        }
        .searchable(text: $filter, placement: .toolbar, prompt: "Filter boards")
        .navigationTitle("Boards in \(repo.displayName)")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { if let onDone { onDone() } else { dismiss() } } }
            ToolbarItem(placement: .confirmationAction) { Button("Done") { commit() } }
        }
        .task {
            var found: [(parent: String, folders: [BoardFileEntry])] = []
            for parent in parents {
                // "attachments" sits next to the lanes of a board, it is never a board itself.
                let folders = await model.listFolders(in: repo, at: parent).filter { $0.name != "attachments" }
                found.append((parent, folders))
            }
            siblings = found
        }
    }
}

/// One level of the repo folder tree. Check a folder to include it as a board; open it to go deeper.
private struct FolderLevel: View {
    @Environment(AppModel.self) private var model
    let repo: AddedRepo
    let path: String
    let title: String
    @Binding var selected: [String: String]
    let commit: () -> Void

    @State private var folders: [BoardFileEntry]?

    private func name(for folderPath: String) -> String {
        folderPath.split(separator: "/").last.map(String.init) ?? repo.name
    }
    private func toggle(_ folderPath: String) {
        if selected[folderPath] != nil { selected[folderPath] = nil }
        else { selected[folderPath] = name(for: folderPath) }
    }

    /// Whether all subfolders are currently selected.
    private var allSubfoldersSelected: Bool {
        guard let folders, !folders.isEmpty else { return false }
        return folders.allSatisfy { selected[$0.path] != nil }
    }

    /// Select or deselect all immediate subfolders.
    private func toggleAllSubfolders() {
        guard let folders else { return }
        if allSubfoldersSelected {
            // Deselect all
            for folder in folders {
                selected[folder.path] = nil
            }
        } else {
            // Select all
            for folder in folders {
                selected[folder.path] = name(for: folder.path)
            }
        }
    }

    var body: some View {
        List {
            Section {
                Button { toggle(path) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: selected[path] != nil ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected[path] != nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        Text(path.isEmpty ? "Use repository root as a board" : "Use \"\(title)\" as a board")
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Section {
                if let folders {
                    if folders.isEmpty {
                        Text("No subfolders").foregroundStyle(.secondary)
                    } else {
                        ForEach(folders, id: \.path) { entry in
                            HStack(spacing: 12) {
                                // Larger tap target for checkbox only
                                Button { toggle(entry.path) } label: {
                                    Image(systemName: selected[entry.path] != nil ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected[entry.path] != nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                NavigationLink {
                                    FolderLevel(repo: repo, path: entry.path, title: entry.name, selected: $selected, commit: commit)
                                        .environment(model)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "folder.fill").foregroundStyle(.tint)
                                        Text(entry.name)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading…").foregroundStyle(.secondary) }
                }
            } header: {
                HStack {
                    Text("Folders")
                    Spacer()
                    if let folders, !folders.isEmpty {
                        Button(allSubfoldersSelected ? "Deselect All" : "Select All") {
                            toggleAllSubfolders()
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                    }
                }
            }
        }
        .navigationTitle(path.isEmpty ? "Select Boards" : title)
        .task { folders = await model.listFolders(in: repo, at: path) }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { commit() } }
        }
    }
}

/// ⌘N with no board open: which board the new task is for. Boards as the sidebar shows
/// them, by repository; picking one opens it and starts the task there.
struct NewTaskBoardPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("New Task")
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 20).padding(.top, 18)
            Text("Which board is it for?")
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 10)
            if model.addedRepos.allSatisfy({ $0.boards.isEmpty }) {
                ContentUnavailableView("No Boards", systemImage: "square.stack.3d.up",
                                       description: Text("Add a board to the sidebar first."))
                    .frame(maxHeight: .infinity)
            }
            List {
                ForEach(model.addedRepos.filter { !$0.boards.isEmpty }) { repo in
                    Section(repo.displayName) {
                        ForEach(repo.boards) { board in
                            Button {
                                Task { await model.startNewTask(in: repo, board: board) }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: board.icon ?? BoardAppearance.defaultIcon)
                                        .foregroundStyle(Color(boardColor: board.color))
                                        .frame(width: 20)
                                    Text(board.name)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(Theme.panel)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 380, height: 420)
        .background(Theme.panel)
    }
}

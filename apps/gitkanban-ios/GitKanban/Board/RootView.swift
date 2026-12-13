import GitKittieKit
import GitKanbanKit
import GitPontCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Top-level flow: restore → connect → pick a repo → board.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var updates = AppUpdates()

    var body: some View {
        NavigationStack {
            Group {
                if model.isRestoring {
                    SplashView()
                } else if model.activeRepo != nil || model.isDemo {
                    BoardScreen()
                } else if !model.hasHome {
                    ConnectView()
                } else {
                    HomeView(updates: updates)
                }
            }
        }
        // Changes are sent in the background; this is where you see that they are.
        .overlay(alignment: .bottomTrailing) {
            SyncIndicator().padding(.trailing, 16).padding(.bottom, 12)
        }
        .checksForAppUpdates(updates)
        // A task asked for by another app with no board open (GKM-033).
        .sheet(isPresented: Binding(get: { model.isChoosingBoardForNewTask }, set: { model.isChoosingBoardForNewTask = $0 })) {
            NewTaskBoardPicker().environment(model)
        }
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
            Spacer()

            TasksWordmark()

            ProgressView()
                .controlSize(.regular)
                .padding(.top, 8)

            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.window)
    }
}

/// Provider-agnostic connect: pick GitHub, GitLab.com, or a self-hosted GitLab, and
/// paste a personal access token. A token works against any instance without
/// per-server OAuth registration.
private struct ConnectView: View {
    @Environment(AppModel.self) private var model

    @State private var choice: ProviderChoice = .github
    @State private var serverURL = ""
    @State private var token = ""
    @State private var showOtherProviders = false
    @State private var showLocalBoardPicker = false
    @State private var localFolderURL: URL?
    @State private var webSignIn = WebSignInSession()

    var body: some View {
        Form {
            Group {
                Section {
                    VStack(spacing: 6) {
                        TasksWordmark(markSize: 76, animated: false)
                        Text("Your kanban board is a git repo.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }

                if let device = model.deviceAuth {
                    deviceCodeSection(device)
                } else {
                    Section {
                        Button {
                            Task { await model.startGitHubOAuth() }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.badge.key.fill")
                                Text("Sign in with GitHub").fontWeight(.semibold)
                                Spacer()
                                if model.isConnecting { ProgressView() }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isConnecting)
                    }

                    Section {
                        Button("Other Git provider…") { showOtherProviders.toggle() }
                            .font(.callout)
                        if showOtherProviders {
                            Picker("Provider", selection: $choice) {
                                ForEach(ProviderChoice.allCases) { Text($0.title).tag($0) }
                            }
                            .pickerStyle(.menu)
                            if choice.needsServerURL {
                                TextField("GitLab server URL (e.g. git.acme.com)", text: $serverURL)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            }
                            SecureField("Personal access token", text: $token)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("Connect") { Task { await model.connect(choice: choice, serverURL: serverURL, token: token) } }
                                .disabled(model.isConnecting || token.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }

                    Section {
                        Button("Start without an account") { showLocalBoardPicker = true }
                        Button("Open the demo board") { Task { await model.loadDemo() } }
                            .font(.callout)
                    } footer: {
                        Text("Choose an empty folder in iCloud Drive or Files for a board you keep. The demo is a sample and is not saved.")
                    }

                    Section("Folder on your Mac") {
                        FolderServerPicker()
                    }
                    .font(.callout)
                    .fileImporter(isPresented: $showLocalBoardPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                        switch result {
                        case .success(let urls):
                            guard let url = urls.first else { return }
                            Task { await model.createLocalBoard(in: url, boardName: "My Tasks", laneStyle: .simple) }
                        case .failure(let error):
                            model.errorMessage = "Could not open the selected folder: \(error.localizedDescription)"
                        }
                    }

                }

                if let error = model.errorMessage {
                    Section { Text(error).font(.callout).foregroundStyle(.red) }
                }
            }
            // Rows on the navy, not the system grey (GITKITTIE-095).
            .themedRows()
        }
        .themedList()
        .navigationTitle("Connect")
        .onChange(of: model.deviceAuth?.userCode) { _, userCode in
            if let userCode, let device = model.deviceAuth {
                UIPasteboard.general.string = userCode
                webSignIn.present(device.verificationURI)
            } else {
                webSignIn.close()
            }
        }
    }

    /// Device-flow UI: show the user code, open the verification page in-app, and wait.
    private func deviceCodeSection(_ device: GitOAuthDeviceSession) -> some View {
        Section("Sign in with GitHub") {
            VStack(spacing: 12) {
                Text("GitHub is open in the system sign-in sheet. Paste the copied code there.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(device.userCode)
                    .font(.system(.largeTitle, design: .monospaced).weight(.bold))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                HStack {
                    Button {
                        UIPasteboard.general.string = device.userCode
                    } label: { Label("Copy Code", systemImage: "doc.on.doc") }
                        .buttonStyle(.borderless)
                    Spacer()
                    Text("Waiting for approval…")
                        .font(.callout).foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    ProgressView()
                    Text("Waiting for authorisation…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", role: .cancel) { model.cancelOAuth() }
                        .buttonStyle(.borderless)
                }
                .padding(.top, 4)
            }
            .padding(.vertical, 4)
        }
    }
}

/// The home screen: added repos, each showing the boards you picked from it. Tap a
/// board to open it. Add a repo, then browse it to select boards. Saved locally.
private struct HomeView: View {
    let updates: AppUpdates
    @Environment(AppModel.self) private var model
    @State private var showAdd = false
    @State private var showNewBoard = false
    @State private var showAddServer = false
    @State private var showConnect = false
    @State private var showAISettings = false
    @State private var showNotificationSettings = false
    @State private var browseRepo: AddedRepo?
    @State private var storageRepo: AddedRepo?
    @State private var showReviews = false
    @State private var showAgentUpdates = false
    /// The reviews sheet's navigation: a tapped notification about one request starts on it.
    @State private var reviewPath: [ReviewRef] = []
    @Environment(\.scenePhase) private var scenePhase

    /// "N tasks · 2 In Progress · 5 In Review" for a board row (loads lazily from listings).
    private func boardSubtitle(_ repo: AddedRepo, _ board: SelectedBoard) -> String {
        guard let summary = model.boardSummary(repo, board.folder) else {
            return model.loadingBoardSummaries.contains("\(repo.id)|\(board.folder)") ? "Loading stats…" : board.folder
        }
        var parts = ["\(summary.total) task\(summary.total == 1 ? "" : "s")"]
        parts += summary.active.map { "\($0.count) \($0.name)" }
        return parts.joined(separator: " · ")
    }

    /// Cards that are new or moved lane since the board was last opened.
    private func changedCount(_ repo: AddedRepo, _ board: SelectedBoard) -> Int {
        model.boardSummary(repo, board.folder)?.changed ?? 0
    }

    @State private var showAllTasks = false
    @State private var searchAllTasks = false
    /// Repositories folded shut on the home screen, by id.
    @AppStorage("homeFoldedRepos") private var foldedRepos = ""

    /// What can be done with a repository: choose its boards, or take it off the phone.
    @ViewBuilder private func repoMenu(_ repo: AddedRepo) -> some View {
        Button("Add or Remove Boards…", systemImage: "square.grid.2x2") { browseRepo = repo }
        if model.supportsFileStorage(repo) {
            Button("File Storage…", systemImage: "externaldrive") { storageRepo = repo }
        }
        Button(repo.kind.isFolder ? "Remove Folder" : "Remove Repository", systemImage: "trash", role: .destructive) { model.removeAddedRepo(repo) }
    }

    private func isFolded(_ repo: AddedRepo) -> Bool { foldedRepos.split(separator: "\n").contains(Substring(repo.id)) }
    private func toggleFolded(_ repo: AddedRepo) {
        var ids = foldedRepos.split(separator: "\n").map(String.init)
        if let index = ids.firstIndex(of: repo.id) { ids.remove(at: index) } else { ids.append(repo.id) }
        withAnimation(.snappy(duration: 0.25)) { foldedRepos = ids.joined(separator: "\n") }
    }

    /// A row of the card at the top: icon, name, count.
    private func topRow(_ title: String, _ symbol: String, tint: Color, count: Int, subtitle: String? = nil,
                        loading: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(tint).frame(width: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            if loading { ProgressView().controlSize(.small) }
            if count > 0 { CountBadge(count: count) }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    private var addMenu: some View {
        Group {
            if model.isConnected {
                Button("Create a New Board…", systemImage: "plus.square") { showNewBoard = true }
                Button("Add Repository…", systemImage: "book.closed") { showAdd = true }
            }
            Button("Add Folder Server…", systemImage: "server.rack") { showAddServer = true }
        }
    }

    private func boardRow(_ repo: AddedRepo, _ board: SelectedBoard) -> some View {
        Button {
            Task { await model.openBoard(repo, folder: board.folder) }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: board.icon ?? BoardAppearance.defaultIcon)
                    .font(.title3).foregroundStyle(Color(boardColor: board.color)).frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(board.name).font(.body).foregroundStyle(.primary)
                    // Every count in full: wraps onto a second line instead of ending in "…" (GITKITTIE-151).
                    Text(boardSubtitle(repo, board)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if changedCount(repo, board) > 0 {
                    CountBadge(count: changedCount(repo, board), color: Color(boardColor: board.color))
                        .accessibilityLabel("\(changedCount(repo, board)) new or moved since you last opened it")
                }
            }
            .padding(.leading, 30).padding(.trailing, 16).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task { await model.loadBoardCount(repo, board.folder) }
        .contextMenu {
            Button(board.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                   systemImage: board.isFavorite ? "star.slash" : "star") {
                withAnimation(.snappy(duration: 0.25)) { model.setFavorite(board, in: repo, !board.isFavorite) }
            }
            Divider()
            Button("Remove", systemImage: "minus.circle", role: .destructive) { model.removeBoard(board, from: repo) }
        }
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    TasksMark(animated: false).frame(width: 30, height: 30).foregroundStyle(.primary)
                    Text("Tasks").font(.title2.weight(.bold))
                    Spacer()
                    Menu {
                        addMenu
                        Divider()
                        Button("AI Settings…", systemImage: "sparkles") { showAISettings = true }
                        Button("Notifications…", systemImage: "bell") { showNotificationSettings = true }
                        Divider()
                        if let login = model.connection?.login {
                            Text("Signed in as \(login)")
                            Button("Sign Out", role: .destructive) { model.signOut() }
                        } else {
                            Button("Connect a Git Provider…", systemImage: "person.badge.key") { showConnect = true }
                        }
                    } label: {
                        Image(systemName: "ellipsis").font(.body.weight(.semibold))
                            .frame(width: 36, height: 36).background(Theme.bar, in: Circle())
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("homeMenu")
                }
                .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    Button { searchAllTasks = false; showAllTasks = true } label: {
                        topRow("All Tasks", "tray.full", tint: .accentColor, count: model.allTasksCount)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("homeAllTasksRow")
                    Button { showAgentUpdates = true } label: {
                        topRow("Updates", "bubble.left.and.bubble.right", tint: .accentColor, count: model.unseenUpdateCount)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("homeUpdatesRow")
                    // Always there, also with nothing to review, and saying whether it is still
                    // loading or up to date: no waiting for the row to appear.
                    let waiting = model.pendingReviewTotal
                    Divider().padding(.leading, 58)
                    Button { showReviews = true } label: {
                        topRow("Reviews", waiting > 0 ? "checkmark.seal.fill" : "checkmark.seal", tint: .orange, count: waiting,
                               subtitle: AppModel.reviewRowStatus(loading: model.isLoadingReviewInbox, loaded: model.hasLoadedReviewInbox,
                                                                  hasReviews: model.hasReviews, waiting: waiting,
                                                                  checkedAt: model.reviewInboxCheckedAt),
                               loading: model.isLoadingReviewInbox)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("homeReviewsRow")
                }
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))

                // A board that appeared in a repository you already have: add it, or not.
                ForEach(model.boardSuggestions) { suggestion in
                    VStack(alignment: .leading, spacing: 10) {
                        Label("New board: \(suggestion.name)", systemImage: "sparkles.rectangle.stack").font(.headline)
                        Text("\(suggestion.repoName) has a board that is not on this phone yet. Add it?")
                            .font(.callout).foregroundStyle(.secondary)
                        HStack {
                            Button("Add") { model.addSuggestedBoard(suggestion) }.buttonStyle(.borderedProminent)
                            Button("Not Now") { model.dismissBoardSuggestion(suggestion) }.buttonStyle(.bordered)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityIdentifier("boardSuggestion")
                }

                // A newer Tasks in the App Store: Update opens its page there.
                if updates.offer != nil {
                    UpdateAvailableNotice(updates: updates)
                }

                // Pinned boards, across every repository (GITKITTIE-153).
                if !model.favoriteBoards.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 12) {
                            Image(systemName: "star.fill").foregroundStyle(.yellow).frame(width: 28)
                            Text("Favorites").font(.callout).foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.leading, 16).padding(.vertical, 10)
                        .accessibilityAddTraits(.isHeader)
                        ForEach(model.favoriteBoards) { favorite in boardRow(favorite.repo, favorite.board) }
                    }
                    .accessibilityIdentifier("homeFavorites")
                }

                ForEach(model.addedRepos) { repo in
                    VStack(alignment: .leading, spacing: 0) {
                        Button { toggleFolded(repo) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: repo.symbolName).foregroundStyle(.secondary).frame(width: 28)
                                Text(repo.displayName).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(isFolded(repo) ? -90 : 0))
                            }
                            .padding(.leading, 16).padding(.trailing, 52).padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(repo.displayName), \(isFolded(repo) ? "folded" : "open")")
                        .contextMenu { repoMenu(repo) }
                        // The same choices in sight: adding a board should not need a long press.
                        .overlay(alignment: .trailing) {
                            Menu { repoMenu(repo) } label: {
                                Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary)
                                    .frame(width: 44, height: 40).contentShape(Rectangle())
                            }
                            .padding(.trailing, 6)
                            .accessibilityLabel("\(repo.displayName) options")
                            .accessibilityIdentifier("repoOptions")
                        }
                        if !isFolded(repo) {
                            if repo.boards.isEmpty {
                                Button { browseRepo = repo } label: {
                                    Label("Browse boards…", systemImage: "square.grid.2x2")
                                        .padding(.leading, 30).padding(.vertical, 10)
                                }
                            }
                            ForEach(model.unpinnedBoards(of: repo)) { board in boardRow(repo, board) }
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 96)
        }
        .background(Theme.window)
        // Home, add, search: the three things a thumb reaches for.
        .safeAreaInset(edge: .bottom) {
            HStack {
                Image(systemName: "house.fill").font(.title3).frame(width: 56, height: 44)
                    .accessibilityLabel("Home").accessibilityAddTraits(.isSelected)
                Spacer()
                Menu { addMenu } label: {
                    Image(systemName: "plus").font(.title2.weight(.semibold)).foregroundStyle(.white)
                        .frame(width: 54, height: 54).background(Color.accentColor, in: Circle())
                }
                .accessibilityLabel("Add")
                .accessibilityIdentifier("homeAdd")
                Spacer()
                Button { searchAllTasks = true; showAllTasks = true } label: {
                    Image(systemName: "magnifyingglass").font(.title3).frame(width: 56, height: 44)
                }
                .accessibilityLabel("Search tasks")
                .accessibilityIdentifier("homeSearch")
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 22).padding(.vertical, 6)
            .themedBar(in: Capsule())
            .padding(.horizontal, 20).padding(.bottom, 4)
        }
    }

    var body: some View {
        Group {
            if model.addedRepos.isEmpty {
                ContentUnavailableView {
                    Label("No Boards", systemImage: "square.stack.3d.up")
                } description: {
                    Text("Add a repository or a folder server, then browse it to pick which boards to show.")
                } actions: {
                    if model.isConnected {
                        Button("Create a New Board") { showNewBoard = true }.buttonStyle(.borderedProminent)
                        Button("Add Repository") { showAdd = true }.buttonStyle(.borderedProminent)
                    }
                    Button("Add Folder Server") { showAddServer = true }
                }
            } else {
                home
            }
        }
        .overlay {
            if model.isLoadingBoard {
                ProgressView("Opening board…").padding()
                    .themedBar(in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .navigationTitle("Boards")
        .safeAreaInset(edge: .top, spacing: 0) {
            if let warning = model.providerAPIWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.regularMaterial)
                    .accessibilityIdentifier("providerAPIWarning")
            }
        }
        .toolbar(model.addedRepos.isEmpty ? .visible : .hidden, for: .navigationBar)
        .sheet(isPresented: $showAllTasks) {
            NavigationStack { AllTasksView(startSearching: searchAllTasks) }.environment(model)
        }
        // ⌘0 on a keyboard, and the command bar's "Open All Tasks".
        .onChange(of: model.isShowingAllTasks) { _, wanted in
            guard wanted else { return }
            model.isShowingAllTasks = false
            searchAllTasks = false
            showAllTasks = true
        }
        .refreshable {
            await model.refreshBoardSummaries()
            await model.refreshBoardSuggestions()
            await model.loadReviewInbox()
        }
        // Reviews on every board: on launch, whenever the app comes forward, and when a
        // board is added or removed.
        .task(id: "\(scenePhase == .active)\n\(model.reviewInboxKey)") { if scenePhase == .active { await model.loadReviewInbox() } }
        .sheet(isPresented: $showReviews, onDismiss: { reviewPath = [] }) {
            NavigationStack(path: $reviewPath) { ReviewInboxView() }
                // A request that was just finished shows its own "Next Review" / "All caught up": no banner or
                // closing over it while one is open.
                .reviewCompletion(showsBanner: reviewPath.isEmpty) { if reviewPath.isEmpty { showReviews = false } }
                .environment(model)
        }
        .sheet(isPresented: $showAgentUpdates) { NavigationStack { AgentUpdatesView() }.environment(model) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if model.isConnected {
                        Button("Add Repository…", systemImage: "book.closed") { showAdd = true }
                    }
                    Button("Add Folder Server…", systemImage: "server.rack") { showAddServer = true }
                } label: { Image(systemName: "plus") }
            }
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Button("AI Settings…", systemImage: "sparkles") { showAISettings = true }
                    Button("Notifications…", systemImage: "bell") { showNotificationSettings = true }
                    if let login = model.connection?.login {
                        Text("Signed in as \(login)")
                        Button("Sign Out", role: .destructive) { model.signOut() }
                    } else {
                        Button("Connect a Git Provider…", systemImage: "person.badge.key") { showConnect = true }
                    }
                } label: { Image(systemName: "person.crop.circle") }
            }
        }
        .sheet(isPresented: $showAISettings) { AISettingsSheet().environment(model) }
        .sheet(isPresented: $showNotificationSettings) { NotificationSettingsSheet().environment(model) }
        // A tapped notification about reviews opens them, at the request it names.
        .onChange(of: model.wantsReviews, initial: true) { _, wants in
            guard wants else { return }
            model.wantsReviews = false
            if let ref = model.reviewsFocusRequest { reviewPath = [ref]; model.reviewsFocusRequest = nil }
            showReviews = true
        }
        .sheet(isPresented: $showAdd) { NavigationStack { AddRepoView() }.environment(model) }
        .sheet(isPresented: $showNewBoard) { NewBoardSheet().environment(model) }
        .sheet(isPresented: $showAddServer) {
            NavigationStack {
                Form {
                    Group {
                        Section {
                            FolderServerPicker { added in
                                showAddServer = false
                                browseRepo = added
                            }
                        } header: {
                            Text("On this network")
                        } footer: {
                            Text("Once added, a server keeps working away from home over Tailscale.")
                        }
                        if let error = model.errorMessage {
                            Section { Text(error).font(.callout).foregroundStyle(.red) }
                        }
                    }
                    // Rows on the navy, not the system grey (GITKITTIE-095).
                    .themedRows()
                }
                .themedList()
                .navigationTitle("Add Folder Server")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { showAddServer = false } } }
            }
            .environment(model)
        }
        .sheet(isPresented: $showConnect) {
            NavigationStack { ConnectView() }
                .environment(model)
                .onChange(of: model.isConnected) { _, connected in if connected { showConnect = false } }
        }
        .sheet(item: $browseRepo) { repo in NavigationStack { BoardPickerView(repo: repo) }.environment(model) }
        .sheet(item: $storageRepo) { repo in NavigationStack { StorageSettingsSheet(repo: repo) }.environment(model) }
    }
}

/// Pick a repository from the account to add. After adding, browse it to select boards.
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
                .themedRows()
                .themedList()
                .searchable(text: $query, prompt: "Filter repositories")
                .refreshable { await model.loadRepos() }
            }
        }
        .navigationTitle("Add Repository")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
        }
        .task { await model.loadRepos() }
        .navigationDestination(item: $picked) { repo in
            BoardPickerView(repo: repo, onDone: { dismiss() }, removeOnCancel: removePickedOnCancel)
        }
    }
}

/// Browse a repo's folders and check whichever ones you want as boards — no scanning
/// or heuristics; you pick the folders directly, at any depth.
private struct BoardPickerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let repo: AddedRepo
    var onDone: (() -> Void)? = nil
    var removeOnCancel: Bool = false

    /// folder path → display name of the boards you've checked.
    @State private var selected: [String: String] = [:]
    @State private var didCommit = false

    var body: some View {
        FolderLevel(repo: repo, path: "", title: repo.name, selected: $selected) {
            let boards = selected.map { SelectedBoard(folder: $0.key, name: $0.value) }
            model.setBoards(boards, for: repo.id)
            didCommit = true
            if let onDone { onDone() } else { dismiss() }
        }
        .onAppear {
            if selected.isEmpty {
                selected = Dictionary(uniqueKeysWithValues: repo.boards.map { ($0.folder, $0.name) })
            }
        }
        .onDisappear { if !didCommit && removeOnCancel { model.removeAddedRepo(repo) } }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
}

/// One level of the repo folder tree. Check a folder to include it as a board; tap it to
/// go deeper. Done saves from any level.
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
            Group {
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
                                            .frame(width: 28, height: 28)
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
                            .textCase(nil)
                        }
                    }
                }
            }
            // Rows on the navy, not the system grey (GITKITTIE-095).
            .themedRows()
        }
        .themedList()
        .navigationTitle(path.isEmpty ? "Select Boards" : title)
        .navigationBarTitleDisplayMode(.inline)
        .task { folders = await model.listFolders(in: repo, at: path) }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { commit() }
            }
        }
    }
}

/// Address field + connect button for a GitKanban folder server.
struct AddFolderServerRow: View {
    @Environment(AppModel.self) private var model
    var onAdded: (AddedRepo) -> Void = { _ in }
    @State private var address = ""
    @State private var isChecking = false

    var body: some View {
        TextField("my-mac.tailnet.ts.net", text: $address)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .submitLabel(.go)
            .onSubmit(connect)
            .accessibilityIdentifier("folderServerAddress")
        Button(action: connect) {
            HStack {
                Image(systemName: "server.rack")
                Text("Connect to Folder Server")
                Spacer()
                if isChecking { ProgressView() }
            }
        }
        .disabled(isChecking || address.trimmingCharacters(in: .whitespaces).isEmpty)
        .accessibilityIdentifier("connectFolderServer")
    }

    private func connect() {
        guard !isChecking else { return }
        isChecking = true
        Task {
            defer { isChecking = false }
            if let added = await model.addFolderServer(address) { onAdded(added) }
        }
    }
}

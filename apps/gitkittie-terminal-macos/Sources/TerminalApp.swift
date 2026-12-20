import SwiftUI
import Security
import os
#if os(macOS)
import AppKit
import ServiceManagement
#else
import UIKit
import AVFoundation
import VisionKit
#endif

#if os(iOS)
enum MobileTerminalTheme {
    static let background = Color(red: 0.045, green: 0.066, blue: 0.115)
    static let surface = Color(red: 0.075, green: 0.104, blue: 0.17)
    static let line = Color(red: 0.15, green: 0.21, blue: 0.30)
    static let accent = Color(red: 0.30, green: 0.82, blue: 0.96)
}

extension View {
    func mobileTerminalForm() -> some View {
        scrollContentBackground(.hidden)
            .background(MobileTerminalTheme.background)
            .navigationBarTitleDisplayMode(.inline)
    }
}
#endif

extension View {
    /// The surface of a plain sidebar row on iOS; a session row sets its own, so the selected one can take a tint.
    @ViewBuilder func terminalRowSurface() -> some View {
        #if os(iOS)
        listRowBackground(MobileTerminalTheme.surface)
        #else
        self
        #endif
    }
}

@main
struct GitKittieTerminalApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(TerminalMacAppDelegate.self) private var appDelegate
    init() { TerminalHangWatchdog.shared.start() }
    #else
    init() {
        TerminalHangWatchdog.shared.start()
        TerminalNotifications.shared.activate()
    }
    #endif

    var body: some Scene {
        #if os(macOS)
        WindowGroup {
            if #available(macOS 15, *) {
                TerminalBrowser().environment(appDelegate.serverMode)
                    .thinScrollers()
                    .containerBackground(TerminalChrome.chrome, for: .window)
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            } else {
                TerminalBrowser().environment(appDelegate.serverMode)
                    .thinScrollers()
                    .toolbarBackground(TerminalChrome.chrome, for: .windowToolbar)
            }
        }
        .defaultSize(width: 1150, height: 720)
        .commands { TerminalSessionCommands() }
        Settings { TerminalStartupSettings().environment(appDelegate.serverMode) }
        #else
        WindowGroup { TerminalBrowser() }
        #endif
    }
}

#if os(macOS)
private struct TerminalStartupSettings: View {
    static let reopenKey = "terminal.reopenLastSession"
    @AppStorage(Self.reopenKey) private var reopen = false
    @AppStorage(TerminalCommandFolds.preferenceKey) private var collapseCommands = true
    @AppStorage(MacServerMode.reopenAfterCrashKey) private var reopenAfterCrash = false
    @AppStorage(TerminalNotifications.needsYouKey) private var notifyNeedsYou = true
    @AppStorage(TerminalNotifications.finishedKey) private var notifyFinished = false
    @Environment(MacServerMode.self) private var serverMode
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var issue: String?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Toggle("Open Agents at Login", isOn: Binding(
                get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                set: setLogin
            ))
            if loginStatus == .requiresApproval {
                Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
            Toggle("Reopen Agents After a Crash", isOn: $reopenAfterCrash)
            if let issue = serverMode.crashWatchProblem { Text(issue).foregroundStyle(.orange) }
            Toggle("Reopen Last Session", isOn: $reopen)
            Text("Reconnects to your last session. After this Mac restarts, it can reopen a managed session as a fresh shell.")
                .foregroundStyle(.secondary)
            if let issue { Text(issue).foregroundStyle(.orange) }

            Section("Live Terminal") {
                Toggle("Collapse Command Output", isOn: $collapseCommands)
            }

            TerminalDraftSettingsView()

            Section("Notifications") {
                Toggle("Notify When an Agent Needs You", isOn: $notifyNeedsYou)
                Toggle("Notify When an Agent Finishes", isOn: $notifyFinished)
                Text("Notifications name the session, host and agent. They never include conversation text.")
                    .foregroundStyle(.secondary)
            }

            Section("Power") {
                Toggle("Keep Mac Awake While Agents Work", isOn: Binding(
                    get: { serverMode.keepAwakeForAgents },
                    set: serverMode.setKeepAwakeForAgents
                ))
                Text("The display can turn off. This setting applies to agents running on this Mac.")
                    .foregroundStyle(.secondary)
                if serverMode.agentSleepPrevention.isHolding {
                    Label("Idle sleep paused", systemImage: "bolt.circle")
                        .foregroundStyle(.secondary)
                }
                if let issue = serverMode.agentSleepPrevention.issue {
                    Text(issue).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 430)
        .onChange(of: reopenAfterCrash) { _, enabled in serverMode.watchForCrash(enabled) }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .active { loginStatus = SMAppService.mainApp.status }
        }
    }

    private func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }
}

private struct LastOpenedTerminalSession: Codable {
    let selection: SessionSelection
    let managedID: String?
}

private struct TerminalSessionNavigationKey: FocusedValueKey {
    typealias Value = (Int) -> Void
}

private struct TerminalPaletteKey: FocusedValueKey {
    typealias Value = () -> Void
}

private extension FocusedValues {
    var openTerminalPalette: (() -> Void)? {
        get { self[TerminalPaletteKey.self] }
        set { self[TerminalPaletteKey.self] = newValue }
    }

    var navigateTerminalSessions: ((Int) -> Void)? {
        get { self[TerminalSessionNavigationKey.self] }
        set { self[TerminalSessionNavigationKey.self] = newValue }
    }
}

private struct TerminalSessionCommands: Commands {
    static let autoInputKey = "terminal.autoInput"
    @FocusedValue(\.navigateTerminalSessions) private var navigate
    @FocusedValue(\.openTerminalPalette) private var openPalette
    @AppStorage(TerminalTextSize.preferenceKey) private var fontSize = TerminalTextSize.standard
    @AppStorage(Self.autoInputKey) private var autoInput = true
    @AppStorage(TerminalConnection.takeInputOnFocusKey) private var takeInputOnFocus = true
    @AppStorage(TerminalConnection.takeInputOnTypingKey) private var takeInputOnTyping = false

    var body: some Commands {
        CommandMenu("Sessions") {
            Button("Command Palette…") { openPalette?() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(openPalette == nil)
            Divider()
            Button("Previous Session") { navigate?(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(navigate == nil)
            Button("Next Session") { navigate?(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(navigate == nil)
            Toggle("Take Input When Opening Sessions", isOn: $autoInput)
            Toggle("Take Input When Focused", isOn: $takeInputOnFocus)
            Toggle("Take Input When Typing", isOn: $takeInputOnTyping)
            Divider()
            Button("Make Terminal Text Larger") { fontSize = TerminalTextSize.clamped(fontSize + 1) }
                .keyboardShortcut("=", modifiers: .command)
            Button("Make Terminal Text Smaller") { fontSize = TerminalTextSize.clamped(fontSize - 1) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Reset Terminal Text Size") { fontSize = TerminalTextSize.standard }
                .keyboardShortcut("0", modifiers: .command)
        }
    }
}

enum TerminalChrome {
    static let headerHeight: CGFloat = 43
    static let background = Color(red: 0.057, green: 0.079, blue: 0.13)
    static let chrome = Color(red: 0.072, green: 0.102, blue: 0.17)
    static let line = Color(red: 0.15, green: 0.20, blue: 0.29)
    static let accent = Color(red: 0.30, green: 0.82, blue: 0.96)
}

struct TerminalPanel<Content: View, Actions: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 19, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.vertical, 16)
                .background(TerminalChrome.chrome)
                .accessibilityAddTraits(.isHeader)
            Rectangle().fill(TerminalChrome.line).frame(height: 1)
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(TerminalChrome.line).frame(height: 1)
            HStack(spacing: 12) {
                Spacer()
                actions
            }
            .padding(.horizontal, 22).padding(.vertical, 12)
            .background(TerminalChrome.chrome)
        }
        .background(TerminalChrome.background)
        .tint(TerminalChrome.accent)
    }
}

#endif

struct TerminalSheet<Content: View, SecondaryActions: View, PrimaryActions: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @ViewBuilder let secondary: SecondaryActions
    @ViewBuilder let primary: PrimaryActions

    var body: some View {
        #if os(macOS)
        TerminalPanel(title: title) {
            content.scrollContentBackground(.hidden)
        } actions: {
            secondary
            primary
        }
        .thinScrollers()
        #else
        NavigationStack {
            content
                .mobileTerminalForm()
                .navigationTitle(title)
                .tint(MobileTerminalTheme.accent)
                .toolbar {
                    ToolbarItemGroup(placement: .cancellationAction) { secondary }
                    ToolbarItemGroup(placement: .confirmationAction) { primary }
                }
        }
        #endif
    }
}

private struct HostViewState: Codable, Equatable {
    var sessions: [TerminalSession] = []
    var problem: String?
    var needsKeychainAccess: Bool?
    /// The last answer is kept while a refresh is failing and the host is not yet offline.
    var stale: Bool?
    var socketErrors: [String: String] = [:]
    var lastSeen: Date?
    var projects: [TerminalProject]?
    var recoverable: [RecoverableTerminalSession]?
    var sourceLastSeen: [String: Date]?
    var reportedName: String?
    var loginTools: [String]?
    var folderBrowser: Bool?
    var recentFolders: [RecentSessionFolder]?
    var agents: [TerminalAgentOption]?
    var agentInstructions: TerminalAgentInstructions?
    var maySetupAgents: Bool?
    var imageUploads: Bool?
    var sessionRename: Bool?
    var sessionClose: Bool?
    var sharedAppearance: TerminalHostAppearance?
    var mayEditAppearance: Bool?
    var autoRestore: Bool?
    var accountFallbacks: [String: TerminalAccountFallback]?
    var mayEditHostSettings: Bool?
    var unattendedRestart: TerminalUnattendedRestart?
    /// Where this host puts session worktrees, and whether this device may use git in sessions.
    var worktreeRoot: String?
    var worktreeRootCustom: Bool?
    var worktreeRootDefault: String?
    var gitSessions: Bool?
    /// This host can take part in moving a session to or from another host. Older hosts send none.
    var sessionMove: Bool?
    /// This host can switch a session to another account on demand, and this device may ask for it.
    var accountSwitch: Bool?
    /// The host stores the sidebar's folders and order for every paired device (nil on older hosts, where they stay on
    /// this device), and whether this device may change them.
    var sidebarShared: Bool?
    var sidebarMayEdit: Bool?
    /// The host keeps the inbox's done and later state for every device (nil on older hosts).
    var inboxShared: Bool?
    /// This device may change the shared inbox state (the host refuses a write from a device without control).
    var inboxMayEdit: Bool?

    var canGroupByProject: Bool {
        sessions.count >= 6 && sessions.contains { $0.projectID != nil }
    }

    func projectName(for id: String) -> String {
        if id == TerminalProject.homeID { return "Home Folder" }
        return projects?.first { $0.id == id }?.name ?? id
    }

    func issue(for session: TerminalSession) -> String? {
        problem ?? socketErrors[session.socket]
    }

    func canAttach(to session: TerminalSession) -> Bool {
        lastSeen != nil && issue(for: session) == nil
    }

    /// Whether a click on the session's row opens it. A host-wide problem (a refresh that failed, "Connecting to host…")
    /// does not stop that: the pane then tries to attach and shows what is wrong. Only a problem of the
    /// session's own source does.
    func canOpen(_ session: TerminalSession) -> Bool {
        socketErrors[session.socket] == nil
    }
}

/// The last inventory of each host, kept in the caches folder so the sidebar has sessions the moment the app opens.
/// Written off the main thread, and only when it changed. (It used to be encoded and stored in user defaults on the main
/// thread after every poll, which also redrew the window.)
private enum TerminalInventoryCache {
    private static let queue = DispatchQueue(label: "app.hakobs.gitkittie.terminal.inventory-cache", qos: .utility)
    private static var written: Data?
    private static let log = Logger(subsystem: "app.hakobs.gitkittie.terminal", category: "timing")

    private static var url: URL {
        URL.cachesDirectory.appending(path: "terminal-inventory.json")
    }

    static func load() -> [UUID: HostViewState]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([UUID: HostViewState].self, from: data)
    }

    static func save(_ states: [UUID: HostViewState]) {
        queue.async {
            do {
                let data = try JSONEncoder().encode(states)
                guard data != written else { return }
                try data.write(to: url, options: .atomic)
                written = data
            } catch {
                log.error("could not save the inventory cache: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

struct TerminalBrowser: View {
    private struct SessionTarget: Identifiable {
        let id = UUID()
        let host: TerminalHost
        let session: TerminalSession
    }
    /// A sidebar change made here that the host has not confirmed yet. It is applied again on top of whatever the host
    /// has when another device got there first.
    private struct PendingSidebarEdit {
        let id = UUID()
        let apply: (inout TerminalSidebarOrder) -> Void
        var migration = false
    }
    private struct ProjectGroup: Hashable {
        let hostID: UUID
        let projectID: String
    }
    @AppStorage("terminal.hosts") private var stored = Data()
    @AppStorage("terminal.sidebarOrder") private var storedSidebarOrder = Data()
    @AppStorage("terminal.groupByProject") private var groupByProject = false
    @AppStorage("terminal.sidebarView") private var sidebarView: TerminalSidebarView = .devices
    @AppStorage(LastTerminalRestart.storageKey) private var lastRestart = Data()
    @State private var states: [UUID: HostViewState] = [:]
    @State private var deviceStats: [UUID: TerminalDeviceStats] = [:]
    @State private var selection: SessionSelection?
    /// The "Needs you" inbox is showing in the detail column instead of a session.
    @State private var inboxOpen = false
    @State private var inbox = TerminalInboxModel()
    @State private var reviews = TerminalReviewsModel()
    /// The restore chain of the selected session. A session that continues on another account (or is restored) is a new
    /// tmux session with a new id, so the selection follows the chain rather than the id.
    @State private var selectionLineage: String?
    @State private var followingReplacement = false
    @State private var requestedInput: SessionSelection?
    /// A session whose mode panel was asked for from the sidebar; its pane opens the panel once.
    @State private var modeRequest: SessionSelection?
    #if os(iOS)
    @State private var terminalDrafts: [SessionSelection: String] = [:]
    private enum SidebarReordering { case devices, sessions }
    @State private var sidebarReordering: SidebarReordering?
    #endif
    @State private var collapsed: Set<UUID> = []
    @State private var collapsedProjects: Set<ProjectGroup> = []
    @State private var expandedSubagents: Set<SessionSelection> = []
    @State private var adding = false
    @State private var starting: NewSessionDestinations?
    @State private var removingWorktree: EndedWorktreeRemoval?
    @State private var restartTarget: SessionTarget?
    @State private var renameTarget: SessionTarget?
    @State private var accountTarget: SessionTarget?
    @State private var moveTarget: SessionTarget?
    @State private var movePreferred: UUID?
    @State private var closeTarget: SessionTarget?
    @State private var folderEdit: TerminalFolderEdit?
    @State private var showingStats: TerminalHost?
    @State private var editingAppearance: TerminalHost?
    @State private var settingUpAgents: TerminalHost?
    @State private var usage = TerminalUsageModel()
    @State private var usageBar = TerminalUsageBarController()
    @State private var showingUsage = false
    @State private var showingCrews = false
    @State private var afterUsage: (() -> Void)?
    @State private var editingWakeRelay: TerminalHost?
    private enum WakePhase: String {
        case requesting = "Contacting wake relay…"
        case connecting = "Wake sent. Waiting for host…"
    }
    @State private var wakingHosts: [UUID: WakePhase] = [:]
    @State private var wakeProblems: [UUID: String] = [:]
    @State private var retryingHosts: Set<UUID> = []
    @State private var connectionRetries: [UUID: Int] = [:]
    @State private var restoringHosts: Set<UUID> = []
    @State private var restoreProblems: [UUID: String] = [:]
    @State private var appearanceAfterStats: TerminalHost?
    @State private var preferredCompactColumn = NavigationSplitViewColumn.sidebar
    @State private var savedHostsMemo = MemoizedDecoding<[TerminalHost]>()
    @State private var sidebarOrderMemo = MemoizedDecoding<TerminalSidebarOrder>()
    @State private var favoritesMemo = MemoizedDecoding<Set<[String]>>()
    @State private var revisions = InventoryRevisions()
    @State private var healthBook = TerminalHostHealthBook()
    private var inventoryRevision: InventoryRevisions { revisions }
    @State private var sessionLinkRequest: URL?
    @State private var sessionLinkWork: Task<Void, Never>?
    @State private var problem: String?
    @State private var paletteRegistry = TerminalPaletteRegistry()
    @State private var showingPalette = false
    #if os(iOS)
    @State private var shelfUpdates = TerminalShelfUpdates()
    @State private var showingShelf = false
    #endif
    @State private var paletteRecents: [String] = []
    /// Runs once the iOS palette sheet has gone, so the sheet a command opens is not presented over it.
    @State private var afterPalette: (() -> Void)?
    #if os(iOS)
    @Environment(\.scenePhase) private var browserScenePhase
    #endif
    /// Sessions whose pane is still attaching: their sidebar rows show a spinner.
    @State private var connectingSessions: Set<SessionSelection> = []
    /// Sessions being moved to another account right now; their rows show a spinner.
    @State private var switchingAccounts: Set<SessionSelection> = []
    /// The sidebar layout each host last confirmed, the edits not yet confirmed, and the hosts being written to.
    @State private var sidebarBase: [UUID: TerminalRemoteSidebar] = [:]
    @State private var sidebarPending: [UUID: [PendingSidebarEdit]] = [:]
    @State private var sidebarFlushing: Set<UUID> = []
    #if os(macOS)
    @Environment(MacServerMode.self) private var serverMode
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showingServerMode = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draggedHost: UUID?
    @State private var draggedSession: TerminalSidebarSessionDrag?
    @State private var draggedFolder: TerminalSidebarFolderDrag?
    @State private var hoveredFolder: UUID?
    @State private var hoveredHost: UUID?
    @State private var hoveredProjectGroup: ProjectGroup?
    @State private var selectedInitialSession = false
    @State private var hoveredSession: SessionSelection?
    @AppStorage("terminal.favoriteSessions") private var storedFavorites = Data()
    @AppStorage(TerminalStartupSettings.reopenKey) private var reopenLastSession = false
    @AppStorage("terminal.lastOpenedSession") private var lastOpenedSession = Data()
    #endif

    private var savedHosts: [TerminalHost] { savedHostsMemo.decode(stored, fallback: []) }

    private var sidebarOrder: TerminalSidebarOrder {
        sidebarOrderMemo.decode(storedSidebarOrder, fallback: TerminalSidebarOrder())
    }

    private var hosts: [TerminalHost] {
        let paired = savedHosts
            .map { host in
                let state = states[host.id]
                if let appearance = state?.sharedAppearance {
                    return host.styled(appearance).named(state?.reportedName)
                }
                return host.named(state?.reportedName)
            }
        return sidebarOrder.orderedDevices(paired.filter(\.isLocal) + paired.filter { !$0.isLocal })
    }

    private var destinations: [SessionDestination] {
        hosts.compactMap { host in
            guard let state = states[host.id], state.problem == nil,
                  let projects = state.projects, !projects.isEmpty else { return nil }
            return SessionDestination(host: host, projects: projects,
                                      loginTools: (state.loginTools ?? []).compactMap(TerminalLoginTool.init(rawValue:)),
                                      folderBrowser: state.folderBrowser == true, recentFolders: state.recentFolders ?? [],
                                      agents: state.agents ?? [],
                                      agentSetup: agentSetupContext(for: host),
                                      worktrees: state.gitSessions == true && state.folderBrowser == true,
                                      worktreeRoot: state.worktreeRoot)
        }
    }

    /// Connected hosts that have agents installed, whose subscription usage is worth asking for.
    /// Every Claude Code and Codex session on the hosts that answer: who can be in a crew (Crews panel).
    private var crewAgents: [CrewAgent] {
        hosts.flatMap { host -> [CrewAgent] in
            guard let state = states[host.id], state.problem == nil else { return [] }
            return state.sessions
                .filter { CrewRole.tools.contains($0.agent_name ?? "") && !$0.isLogin && !$0.isNativeITerm && $0.job_id == nil }
                .map { CrewAgent(host: host, session: $0) }
        }
    }

    /// Give an agent a crew role (or take it out), telling the crew's master about the new line-up.
    private func changeCrew(_ agent: CrewAgent, role: String?, board: String) async throws {
        let agents = crewAgents
        if role != nil, let conflict = CrewPlanner.conflict(for: agent, board: board, among: agents) {
            throw TerminalHostError.detail(conflict)
        }
        // The target first: the host picks its handle (a second claude-pro is claude-pro-2), and the master and a
        // replaced master then hear that handle.
        var planned = CrewPlanner.instructions(for: agent, role: role, board: board, among: agents)
        var index = 0
        while index < planned.count {
            let instruction = planned[index]
            let reply = try await TerminalHTTP.changeCrew(instruction.agent.session, on: instruction.agent.host,
                                                          change: instruction.change)
            if index == 0, role != nil, let given = reply.session.agent_handle, given != agent.handle {
                planned = [instruction] + CrewPlanner.instructions(for: agent, role: role, board: board, among: agents,
                                                                   targetHandle: given).dropFirst()
            }
            index += 1
            let hostID = instruction.agent.host.id
            inventoryRevision[hostID, default: 0] += 1
            if let index = states[hostID]?.sessions.firstIndex(where: { $0.stableIdentity == reply.session.stableIdentity }) {
                var updated = reply.session
                // The reply reflects the host's record; a session Terminal did not start keeps its role only here.
                if updated.crew == nil, case .join(let crew) = instruction.change { updated.crew = crew }
                if case .leave = instruction.change { updated.crew = nil }
                states[hostID]?.sessions[index] = updated
            }
        }
        saveInventory()
    }

    /// What each host reports, for the inbox.
    private var inboxSources: [TerminalInboxSource] {
        hosts.compactMap { host in
            guard let state = states[host.id] else { return nil }
            return TerminalInboxSource(host: host, sessions: state.sessions, recoverable: state.recoverable ?? [],
                                       shared: state.inboxShared == true && state.inboxMayEdit != false, canAttach: { state.canAttach(to: $0) })
        }
    }

    private var inboxItems: [TerminalInboxItem] { TerminalInbox.items(from: inboxSources) }

    private var inboxBadge: Int { inbox.needsYouCount(inboxItems) }

    private func showInbox() {
        inboxOpen = true
        preferredCompactColumn = .detail
    }

    private func restoreInboxItem(_ item: TerminalInboxItem) {
        guard let lost = item.recovery, let projects = states[item.host.id]?.projects else { return }
        starting = NewSessionDestinations(choices: [SessionDestination(host: item.host, projects: projects)], recovery: lost)
    }

    /// Forget on an interrupted session: the host stops listing it as recoverable.
    private func forgetInboxItem(_ item: TerminalInboxItem) {
        guard let lost = item.recovery else { return }
        Task { @MainActor in
            do {
                try await TerminalHTTP.forgetSession(id: lost.id, on: item.host)
                await refresh([item.host])
            } catch {
                inbox.error = "Couldn’t forget \(lost.name): \(error.localizedDescription)"
            }
        }
    }

    private func inboxSessionChanged(_ host: TerminalHost, _ updated: TerminalSession) {
        inventoryRevision[host.id, default: 0] += 1
        if let index = states[host.id]?.sessions.firstIndex(where: { $0.stableIdentity == updated.stableIdentity }) {
            states[host.id]?.sessions[index].pending_approval = updated.pending_approval
            states[host.id]?.sessions[index].pending_questions = updated.pending_questions
            saveInventory()
        }
    }

    private func openInboxItem(_ item: TerminalInboxItem) {
        if let session = item.session { select(session, on: item.host) }
    }

    private var usageHosts: [TerminalHost] {
        hosts.filter { host in
            guard let state = states[host.id], state.problem == nil else { return false }
            return !(state.agents ?? []).isEmpty
        }
    }

    private func agentSetupContext(for host: TerminalHost) -> AgentSetupContext {
        let state = states[host.id]
        let revision = state?.agentInstructions?.revision
        let differing = hosts.filter { other in
            guard other.id != host.id, let theirs = states[other.id], theirs.problem == nil,
                  let theirRevision = theirs.agentInstructions?.revision, let revision else { return false }
            return theirRevision != revision
        }.map(\.name)
        return AgentSetupContext(instructions: state?.agentInstructions, maySetup: state?.maySetupAgents == true,
                                 differingHosts: differing,
                                 autoRestore: state?.autoRestore == true,
                                 mayEditHostSettings: state?.mayEditHostSettings == true,
                                 unattendedRestart: state?.unattendedRestart,
                                 worktreeRoot: state?.worktreeRoot, worktreeRootCustom: state?.worktreeRootCustom == true,
                                 worktreeRootDefault: state?.worktreeRootDefault,
                                 applyWorktreeRoot: { root, custom in
            inventoryRevision[host.id, default: 0] += 1
            states[host.id]?.worktreeRoot = root
            states[host.id]?.worktreeRootCustom = custom
            saveInventory()
        },
                                 applyAutoRestore: { enabled in
            inventoryRevision[host.id, default: 0] += 1
            states[host.id]?.autoRestore = enabled
            saveInventory()
        },
                                 accountFallbacks: state?.accountFallbacks ?? [:],
                                 applyAccountFallbacks: { settings in
            inventoryRevision[host.id, default: 0] += 1
            states[host.id]?.accountFallbacks = settings
            saveInventory()
        }) { agents in
            inventoryRevision[host.id, default: 0] += 1
            states[host.id]?.agents = agents
            saveInventory()
        }
    }

    private func restoreAll(on host: TerminalHost) async {
        guard !restoringHosts.contains(host.id) else { return }
        restoringHosts.insert(host.id)
        restoreProblems[host.id] = nil
        defer { restoringHosts.remove(host.id) }
        do {
            let results = try await TerminalHTTP.restoreAll(on: host)
            let failed = results.filter { $0.state != "created" }
            if !failed.isEmpty {
                restoreProblems[host.id] = failed.map { "\($0.name): \($0.message ?? "Could not be restored.")" }
                    .joined(separator: "\n")
            }
        } catch {
            restoreProblems[host.id] = "Restore All failed. \(error.localizedDescription)"
        }
        await refresh([host])
    }

    /// "New Folder…" for the only host, or a list of hosts to make it under.
    @ViewBuilder private var newFolderAction: some View {
        if hosts.count == 1, let host = hosts.first {
            Button("New Folder…", systemImage: "folder.badge.plus") { folderEdit = TerminalFolderEdit(hostID: host.id) }
        } else if hosts.count > 1 {
            Menu("New Folder", systemImage: "folder.badge.plus") {
                ForEach(hosts) { host in
                    Button(host.name, systemImage: host.displayIcon) { folderEdit = TerminalFolderEdit(hostID: host.id) }
                }
            }
        }
    }

    @ViewBuilder private var signInAction: some View {
        let supported = destinations.filter { !$0.loginTools.isEmpty }
        if !supported.isEmpty {
            Button("Sign In to a Tool", systemImage: "person.badge.key") {
                starting = NewSessionDestinations(choices: supported, signIn: true)
            }
        }
    }

    private var recentRestart: SessionTarget? {
        guard let reference = try? JSONDecoder().decode(LastTerminalRestart.self, from: lastRestart),
              let host = hosts.first(where: { $0.id == reference.hostID }) else { return nil }
        let current = states[host.id]?.sessions.first { $0.stableIdentity == reference.session.stableIdentity }
        return SessionTarget(host: host, session: current ?? reference.session)
    }

    /// The header's switcher: the agent sessions with the most recent activity, on every device, besides the open one.
    private func switchChoices(besides current: SessionSelection) -> [TerminalSwitchChoice] {
        let entries = hosts.flatMap { host -> [(TerminalHost, TerminalSession)] in
            guard let state = states[host.id] else { return [] }
            return state.sessions.filter { $0.agent_name != nil && !$0.isLogin && state.canOpen($0)
                && SessionSelection(hostID: host.id, session: $0) != current }.map { (host, $0) }
        }
        return entries.sorted { ($0.1.last_used_at ?? 0) > ($1.1.last_used_at ?? 0) }
            .prefix(TerminalSwitcher.limit).map { host, session in
                let detail = [hosts.count > 1 ? host.name : nil, session.workingOn].compactMap { $0 }
                return TerminalSwitchChoice(id: "\(host.id.uuidString)\u{1F}\(session.stableIdentity.joined(separator: "\u{1F}"))",
                                            name: session.name, detail: detail.isEmpty ? nil : detail.joined(separator: " · "),
                                            open: { select(session, on: host) })
            }
    }

    /// The sessions a flat view (Recent, A to Z, Favorites) lists, across every device.
    private var flatEntries: [(host: TerminalHost, session: TerminalSession)] {
        TerminalSidebarView.entries(sidebarView, hosts: hosts,
                                    sessions: { host in states[host.id].map { orderedSessions(on: host, state: $0) } ?? [] },
                                    isFavorite: { session, host in sidebarOrder.isFavorite(session, on: host.id) })
    }

    @ViewBuilder private var flatSections: some View {
        let entries = flatEntries
        if entries.isEmpty, !hosts.isEmpty {
            Text(sidebarView == .favorites ? "No favorites yet. Add one from a session's menu." : "No sessions.")
                .font(.callout).foregroundStyle(.secondary)
                .terminalRowSurface()
        }
        ForEach(entries, id: \.session.stableIdentity.description) { entry in
            if let state = states[entry.host.id] {
                sessionRowItem(entry.session, in: [], on: entry.host, state: state, listCount: 1,
                               device: hosts.count > 1 ? entry.host.name : nil)
            }
        }
    }

    @ViewBuilder private var sessionSections: some View {
        if hosts.isEmpty {
            #if os(macOS)
            Button("Add Host", systemImage: "plus") { adding = true }
            #else
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "terminal")
                    .font(.system(size: 27, weight: .medium))
                    .foregroundStyle(MobileTerminalTheme.accent)
                    .frame(width: 58, height: 58)
                    .background(MobileTerminalTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityHidden(true)
                Text("Connect a host").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("Open and control sessions on your Macs and Linux servers.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Add Host", systemImage: "plus") { adding = true }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(MobileTerminalTheme.background)
            }
            .padding(.vertical, 13)
            .listRowBackground(MobileTerminalTheme.surface)
            #endif
        }
        if sidebarView != .devices {
            #if os(macOS)
            flatSections
            #else
            Section { flatSections } header: {
                Text(sidebarView.title).font(.subheadline.weight(.semibold)).textCase(nil)
            }
            #endif
        } else {
            deviceSections
        }
    }

    @ViewBuilder private var deviceSections: some View {
        let devices = hosts
        let deviceOrder = devices.map(\.id)
        ForEach(devices) { host in
            #if os(macOS)
            hostHeader(host, canReorder: deviceOrder.count > 1, isFirst: host.id == deviceOrder.first)
                .selectionDisabled()
                .modifier(TerminalSidebarDrop(type: TerminalSidebarSessionDrag.deviceType,
                                              edge: insertionEdge(draggedHost, onto: host.id, in: deviceOrder)) {
                    (source: UUID) in
                    dropDevice(source, onto: host.id)
                    draggedHost = nil
                })
            if !collapsed.contains(host.id) {
                rows(for: host)
            }
            #else
            Section {
                if !collapsed.contains(host.id) {
                    rows(for: host)
                }
            } header: {
                hostHeader(host)
            }
            #endif
        }
    }

    private func hostHeader(_ host: TerminalHost, canReorder: Bool = false, isFirst: Bool = false) -> some View {
        HStack(spacing: 8) {
            Button {
                if collapsed.remove(host.id) == nil { collapsed.insert(host.id) }
            } label: {
                #if os(macOS)
                TerminalSidebarHostTitle(name: host.name, icon: host.displayIcon, color: host.displayColor,
                                         collapsed: collapsed.contains(host.id))
                #else
                HStack(spacing: 9) {
                    Image(systemName: host.displayIcon).foregroundStyle(host.displayColor)
                    Text(host.name)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                    Image(systemName: collapsed.contains(host.id) ? "chevron.right" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .font(.subheadline.weight(.semibold))
                .textCase(nil)
                .contentShape(Rectangle())
                #endif
            }
            .accessibilityAddTraits(.isHeader)
            .contextMenu { hostActions(for: host) }
            #if os(macOS)
            .modifier(TerminalSidebarDrag(type: TerminalSidebarSessionDrag.deviceType, item: host.id,
                                          title: host.name, icon: host.displayIcon, tint: host.displayColor, enabled: canReorder) {
                draggedHost = host.id
            })
            .modifier(TerminalHostSessionDrop { source in
                removeFromFolder(source, on: host)
                draggedSession = nil
            })
            #endif
            #if os(iOS)
            Spacer()
            #endif
            if retryingHosts.contains(host.id) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Retrying \(host.name)")
            } else if let state = states[host.id], state.problem != nil || !state.socketErrors.isEmpty {
                Button {
                    Task { await retryConnection(to: host) }
                } label: {
                    Image(systemName: "arrow.clockwise.circle")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .disabled(wakingHosts[host.id] != nil)
                .accessibilityLabel("Retry Connection to \(host.name)")
                .accessibilityIdentifier("terminal-retry-host")
                .help("Retry Connection")
            }
            Menu {
                hostActions(for: host)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("Actions for \(host.name)")
            .help("Device Actions")
            #if os(macOS)
            .menuIndicator(.hidden)
            .fixedSize()
            // The actions button shows while the pointer is on the host; it stays reachable to VoiceOver and the keyboard.
            .opacity(hoveredHost == host.id ? 1 : 0)
            #endif
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .padding(.leading, TerminalSidebarMetrics.base)
        .padding(.top, isFirst ? 2 : TerminalSidebarMetrics.hostGap)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredHost = host.id }
            else if hoveredHost == host.id { hoveredHost = nil }
        }
        .animation(.easeOut(duration: 0.12), value: hoveredHost == host.id)
        #endif
    }

    @ViewBuilder private func hostActions(for host: TerminalHost) -> some View {
        if destinations.contains(where: { $0.id == host.id }) {
            Button("New Session", systemImage: "terminal") {
                starting = NewSessionDestinations(choices: destinations, preferredHost: host.id)
            }
        }
        Button("New Folder…", systemImage: "folder.badge.plus") {
            folderEdit = TerminalFolderEdit(hostID: host.id)
        }
        Button("Retry Connection", systemImage: "arrow.clockwise") {
            Task { await retryConnection(to: host) }
        }
        .disabled(retryingHosts.contains(host.id) || wakingHosts[host.id] != nil)
        Button("Device Stats", systemImage: "gauge.with.dots.needle.33percent") { showingStats = host }
        if canEditAppearance(host) {
            Button("Edit Host Appearance", systemImage: "paintpalette") { editingAppearance = host }
        }
        if let state = states[host.id], state.problem == nil, !(state.agents ?? []).isEmpty {
            Button("Agent Setup…", systemImage: "person.badge.key") { settingUpAgents = host }
        }
        if let state = states[host.id], state.problem == nil, let recovered = state.recoverable,
           let projects = state.projects {
            recoveryMenu("Closed Managed Sessions", sessions: recovered.filter { $0.interrupted_by_reboot != true },
                         host: host, projects: projects)
        }
        if !host.isLocal {
            if host.wakeRelayURL != nil, states[host.id]?.problem != nil {
                Button("Wake Host", systemImage: "bolt") { Task { await wake(host) } }
                    .disabled(wakingHosts[host.id] != nil || retryingHosts.contains(host.id))
            }
            Button("Wake Relay Settings", systemImage: "bolt.horizontal.circle") { editingWakeRelay = host }
        }
        Button("Remove Host", systemImage: "trash", role: .destructive) { remove(host) }
    }

    @ViewBuilder private func recoveryMenu(_ title: String, sessions: [RecoverableTerminalSession],
                                           host: TerminalHost, projects: [TerminalProject],
                                           offersRestoreAll: Bool = false) -> some View {
        if !sessions.isEmpty {
            Menu(title, systemImage: "clock.arrow.circlepath") {
                if offersRestoreAll && sessions.count > 1 {
                    Button("Restore All", systemImage: "arrow.clockwise.circle") {
                        Task { await restoreAll(on: host) }
                    }
                    .disabled(restoringHosts.contains(host.id))
                    Divider()
                }
                ForEach(sessions) { source in
                    Button {
                        starting = NewSessionDestinations(choices: [
                            SessionDestination(host: host, projects: projects)
                        ], recovery: source)
                    } label: {
                        if let usedAt = source.last_used_at {
                            let relative = Date(timeIntervalSince1970: usedAt).formatted(.relative(presentation: .named))
                            Label("\(source.name) · Last used \(relative)", systemImage: "arrow.clockwise")
                        } else {
                            Label(source.name, systemImage: "arrow.clockwise")
                        }
                    }
                    if let worktree = source.worktree {
                        Button("Remove Worktree of \(source.name)…", systemImage: "trash") {
                            removingWorktree = EndedWorktreeRemoval(host: host, session: source, worktree: worktree)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var workspaceDetail: some View {
        if inboxOpen {
            TerminalInboxView(items: inboxItems, sources: inboxSources, model: inbox, open: openInboxItem,
                              restore: restoreInboxItem, forget: forgetInboxItem, sessionChanged: inboxSessionChanged)
        } else if let selection, let host = hosts.first(where: { $0.id == selection.hostID }),
           let state = states[host.id],
           let target = state.sessions.first(where: { SessionSelection(hostID: host.id, session: $0) == selection }) {
            SessionPane(host: host, terminal: target, projectName: target.projectID.map { state.projectName(for: $0) },
                        reachable: state.canAttach(to: target), availabilityIssue: state.issue(for: target),
                        imageUploads: state.imageUploads == true,
                        lastConfirmedAt: state.sourceLastSeen?[target.socket],
                        connectionRetry: connectionRetries[host.id, default: 0],
                        requestInitialInput: selection == requestedInput,
                        connecting: { isConnecting in
                            if isConnecting { connectingSessions.insert(selection) }
                            else { connectingSessions.remove(selection) }
                        },
                        resolveParent: parentLink, taskLink: taskLink(for: target, on: host), detach: detachSelection,
                        renameSession: canRename(target, in: state) ? {
                            renameTarget = SessionTarget(host: host, session: target)
                        } : nil,
                        agentOptions: target.agentActivity?.name.flatMap { name in
                            state.agents?.first { $0.id == name.rawValue }
                        },
                        modeChanged: { updated in
                            if let index = states[host.id]?.sessions.firstIndex(where: { $0.stableIdentity == updated.stableIdentity }) {
                                states[host.id]?.sessions[index].agent_permission = updated.agent_permission
                                states[host.id]?.sessions[index].agent_permission_source = updated.agent_permission_source
                                states[host.id]?.sessions[index].agent_model = updated.agent_model
                                states[host.id]?.sessions[index].agent_model_label = updated.agent_model_label
                                states[host.id]?.sessions[index].pending_approval = updated.pending_approval
                                states[host.id]?.sessions[index].pending_questions = updated.pending_questions
                                saveInventory()
                            }
                        },
                        requestModePanel: selection == modeRequest,
                        modePanelShown: { modeRequest = nil },
                        showRestart: { restartTarget = SessionTarget(host: host, session: target) },
                        continueOnAccount: canContinueOnAccount(target, in: state) ? {
                            accountTarget = SessionTarget(host: host, session: target)
                        } : nil,
                        limitAnswered: { answer in applyLimitAnswer(answer, to: target, on: host) },
                        sessionReplaced: { followReplacement(on: host) },
                        accountChoices: target.offersAccountSwitch(hostSupports: state.accountSwitch == true,
                                                                   reachable: state.canAttach(to: target))
                            ? usage.reports[host.id] ?? [] : nil,
                        accountSwitching: switchingAccounts.contains(selection),
                        switchAccount: { account in switchAccount(target, on: host, to: account) },
                        cancelAccountSwitch: { cancelQueuedSwitch(target, on: host) },
                        moveSession: canMove(target, from: host, in: state) ? {
                            movePreferred = nil
                            moveTarget = SessionTarget(host: host, session: target)
                        } : nil,
                        git: state.gitSessions == true && target.branch != nil && !target.isLogin && target.job_id == nil
                            && !target.isNativeITerm ? SessionGit(canRemoveWorktree: state.sessionClose == true) {
                            states[host.id]?.sessions.removeAll { $0.stableIdentity == target.stableIdentity }
                            inventoryRevision[host.id, default: 0] += 1
                            detachSelection()
                            saveInventory()
                            Task { await refresh([host]) }
                        } : nil,
                        problemAction: { action in handleProblemAction(action, on: host, session: target, state: state) },
                        canWake: host.wakeRelayURL != nil && !host.isLocal,
                        switcher: TerminalSwitcher(choices: switchChoices(besides: selection), showAll: togglePalette))
                .id(selection)
                #if os(iOS)
                .environment(\.terminalDraft, Binding(
                    get: { terminalDrafts[selection] ?? "" },
                    set: { text in terminalDrafts[selection] = text.isEmpty ? nil : text }
                ))
                #endif
        } else {
            VStack(spacing: 0) {
                if followingReplacement {
                    ProgressView("Continuing the session…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Choose a Session", systemImage: "terminal",
                                           description: Text("Open a running terminal from the sidebar."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    /// The top sidebar entry, above All Sessions: how many things wait on the person, and a way into the inbox.
    private var inboxEntry: some View {
        let count = inboxBadge
        return Button { showInbox() } label: {
            HStack(spacing: 10) {
                Image(systemName: "tray.full.fill")
                    .foregroundStyle(count > 0 ? Color.orange : Color.secondary)
                    .frame(width: 20)
                Text("Needs you").font(.body.weight(.medium))
                Spacer(minLength: 4)
                if count > 0 {
                    Text(count.formatted())
                        .font(.caption.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.22), in: Capsule())
                }
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .selectionDisabled()
        #endif
        .accessibilityLabel(count > 0 ? "Needs you, \(count) waiting" : "Needs you")
        .accessibilityIdentifier("terminal-inbox-entry")
    }

    /// Under "Needs you": the reviews waiting in GitKittie Tasks. Opens Tasks on its Reviews list; hidden when Tasks is
    /// not installed. The badge shows only when the count is known and above 0.
    @ViewBuilder private var reviewsEntry: some View {
        if reviews.tasksInstalled {
            let count = reviews.count ?? 0
            Button { reviews.open() } label: {
                HStack(spacing: 10) {
                    Image(systemName: count > 0 ? "checkmark.seal.fill" : "checkmark.seal")
                        .foregroundStyle(count > 0 ? Color.orange : Color.secondary)
                        .frame(width: 20)
                    Text("Reviews").font(.body.weight(.medium))
                    Spacer(minLength: 4)
                    if count > 0 {
                        Text(count.formatted())
                            .font(.caption.weight(.semibold)).monospacedDigit()
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.22), in: Capsule())
                    }
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .selectionDisabled()
            #endif
            .accessibilityLabel(count > 0 ? "Reviews, \(count) waiting. Opens Tasks" : "Reviews. Opens Tasks")
            .accessibilityIdentifier("terminal-reviews-entry")
        }
    }

    #if os(iOS)
    private var mobileWorkspace: some View {
        NavigationSplitView(preferredCompactColumn: $preferredCompactColumn) {
            List(selection: $selection) {
                if sidebarReordering == .devices {
                    ForEach(hosts) { host in
                        Label {
                            Text(host.name)
                        } icon: {
                            Image(systemName: host.displayIcon).foregroundStyle(host.displayColor)
                        }
                        .listRowBackground(MobileTerminalTheme.surface)
                    }
                    .onMove(perform: moveDevices)
                } else {
                    if shelfUpdates.available != nil {
                        Section { TerminalShelfUpdateBar(updates: shelfUpdates) }
                    }
                    Section { inboxEntry; reviewsEntry }
                    sessionSections
                }
            }
            .environment(\.editMode, .constant(sidebarReordering == nil ? .inactive : .active))
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(MobileTerminalTheme.background)
            .navigationTitle("Agents")
            .navigationBarTitleDisplayMode(.inline)
            .navigationSplitViewColumnWidth(min: 220, ideal: 268)
            .safeAreaInset(edge: .bottom, spacing: 0) { sidebarBar }
            .toolbar {
                if sidebarReordering != nil {
                    ToolbarItem {
                        Button("Done") { sidebarReordering = nil }.fontWeight(.semibold)
                    }
                } else if !hosts.isEmpty {
                    ToolbarItem {
                        Menu {
                            Picker("Show", selection: $sidebarView) {
                                ForEach(TerminalSidebarView.allCases) { view in
                                    Label(view.title, systemImage: view.icon).tag(view)
                                }
                            }
                            .pickerStyle(.inline)
                            Section {
                                Button("Reorder Devices", systemImage: "arrow.up.arrow.down") { sidebarReordering = .devices }
                                    .disabled(hosts.count < 2)
                                Button("Reorder Sessions", systemImage: "arrow.up.arrow.down") {
                                    sidebarView = .devices
                                    sidebarReordering = .sessions
                                }
                                .disabled(!states.values.contains { $0.sessions.count >= 2 })
                            }
                        } label: {
                            Image(systemName: sidebarView == .devices ? "line.3.horizontal.decrease.circle"
                                  : "line.3.horizontal.decrease.circle.fill")
                        }
                        .accessibilityLabel("Show: \(sidebarView.title)")
                        .accessibilityIdentifier("terminal-sidebar-view")
                    }
                }
                ToolbarItem {
                    Button("Command Palette", systemImage: "magnifyingglass", action: togglePalette)
                        .accessibilityIdentifier("terminal-palette-button")
                }
                if states.values.contains(where: \.canGroupByProject) {
                    ToolbarItem {
                        Button(groupByProject ? "Show Flat List" : "Group by Project",
                               systemImage: groupByProject ? "list.bullet" : "folder") {
                            groupByProject.toggle()
                        }
                        .accessibilityIdentifier("terminal-group-projects")
                    }
                }
                if let recentRestart {
                    ToolbarItem {
                        Button("Last Restart", systemImage: "clock.arrow.circlepath") {
                            restartTarget = recentRestart
                        }
                    }
                }
                ToolbarItem {
                    if destinations.isEmpty {
                        Button("Add Host", systemImage: "plus", action: { adding = true })
                            .accessibilityIdentifier("terminal-add-host")
                    } else {
                        Menu {
                            Button("New Session", systemImage: "terminal") {
                                starting = NewSessionDestinations(choices: destinations)
                            }
                            signInAction
                            newFolderAction
                            Button("Add Host", systemImage: "desktopcomputer") { adding = true }
                            Button("Updates…", systemImage: "arrow.down.app") { showingShelf = true }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("Add")
                        .accessibilityIdentifier("terminal-add-menu")
                    }
                }
            }
        } detail: {
            workspaceDetail.background(MobileTerminalTheme.background)
        }
        .tint(MobileTerminalTheme.accent)
    }
    #else
    private var macWorkspace: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            // Rows are buttons that select themselves (see `sessionRow`), so the list keeps no selection of its own: its grey
            // highlight and its click handling are what made rows ignore clicks.
            List {
                Section {
                    inboxEntry
                    reviewsEntry
                    Button {
                        inboxOpen = false
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "square.stack.3d.up.fill")
                                .foregroundStyle(Theme.accent)
                                .frame(width: 20)
                            Text("All Sessions").font(.body.weight(.medium))
                            Spacer(minLength: 4)
                            Text(states.values.reduce(0) { $0 + $1.sessions.count }.formatted())
                                .font(.caption.weight(.semibold)).monospacedDigit()
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Theme.bar, in: Capsule())
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .selectionDisabled()

                    sidebarViewPicker
                        .selectionDisabled()
                }

                Section(sidebarView == .devices ? "Hosts" : sidebarView.title) {
                    sessionSections
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Theme.sidebar.ignoresSafeArea())
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
            .safeAreaInset(edge: .bottom, spacing: 0) { sidebarBar }
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Image(systemName: "terminal").accessibilityHidden(true)
                }
                .terminalToolbarAppearance()
            }
        } detail: {
            workspaceDetail
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                .background(TerminalChrome.background)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Button {
                            withAnimation {
                                sidebarVisibility = sidebarVisibility == .detailOnly ? .all : .detailOnly
                            }
                        } label: {
                            Image(systemName: "sidebar.left")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(sidebarVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")
                        .help(sidebarVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")
                    }
                    .terminalToolbarAppearance()
                }
        }
        .navigationSplitViewStyle(.balanced)
        .tint(Theme.accent)
        .frame(minWidth: 780, minHeight: 500)
    }

    private func favoriteKey(_ target: TerminalSession, on host: TerminalHost) -> [String] {
        [host.id.uuidString, target.socket, target.id, target.generation]
    }

    private var favoriteSessions: Set<[String]> {
        favoritesMemo.decode(storedFavorites, fallback: [])
    }

    private var sidebarViewPicker: some View {
        Picker("Show", selection: $sidebarView) {
            ForEach(TerminalSidebarView.allCases) { view in
                Image(systemName: view == .favorites && sidebarView == .favorites ? "star.fill" : view.icon)
                    .accessibilityLabel(view.title)
                    .help(view.title)
                    .tag(view)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("terminal-sidebar-view")
        .padding(.vertical, 2)
    }

    /// Favourites from before they were shared, one list on each Mac, move to each host once its sessions are known.
    /// The old list named a session by its identity of that moment, so only sessions listed now can be matched.
    private func moveLocalFavorites(_ sessions: [TerminalSession], hostID: UUID) {
        let stored = favoriteSessions
        guard !stored.isEmpty, let host = hosts.first(where: { $0.id == hostID }),
              states[hostID]?.sidebarMayEdit != false else { return }
        let mine = stored.filter { $0.first == hostID.uuidString }
        guard !mine.isEmpty else { return }
        for session in sessions where mine.contains(favoriteKey(session, on: host)) && !sidebarOrder.isFavorite(session, on: hostID) {
            setFavorite(session, true, on: host)
        }
        if let encoded = try? JSONEncoder().encode(stored.subtracting(mine)) { storedFavorites = encoded }
    }
    #endif

    private func setFavorite(_ session: TerminalSession, _ favorite: Bool, on host: TerminalHost) {
        updateSharedSidebar(on: host.id) { $0.setFavorite(session, favorite, on: host.id) }
    }

    @ViewBuilder private func favoriteAction(_ session: TerminalSession, on host: TerminalHost) -> some View {
        let favorite = sidebarOrder.isFavorite(session, on: host.id)
        Button(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.slash" : "star") {
            setFavorite(session, !favorite, on: host)
        }
    }

    /// The floating bar over the foot of the sidebar: usage gauges, the menu of ways to add things, device stats.
    @ViewBuilder private var sidebarBar: some View {
        if usageBar.placement == .docked { usageBarView(docked: true) }
    }

    /// The bar's content, docked at the foot of the sidebar or inside the notch's panel.
    private func usageBarView(docked: Bool) -> some View {
        #if os(macOS)
        // One compact row: the add menu, the usage at a glance (the full per-account view is the usage panel behind it), then
        // Stats and Server Mode as icons.
        TerminalFloatingBar {
            HStack(spacing: 8) {
                addMenu
                Spacer(minLength: 0)
                TerminalUsageSummary(model: usage, hosts: usageHosts, open: { usageBar.expanded = false; showingUsage = true },
                                     controller: usageBar)
                statsLink
                Button {
                    showingServerMode = true
                } label: {
                    Image(systemName: "server.rack").font(.callout)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Server Mode")
                .accessibilityIdentifier("terminal-server-mode")
                .help("Server Mode")
            }
            .foregroundStyle(.secondary)
        }
        #else
        TerminalFloatingBar(controller: docked ? usageBar : nil) {
            TerminalUsageGauges(model: usage, hosts: usageHosts) { usageBar.expanded = false; showingUsage = true }
            HStack(spacing: 14) {
                addMenu
                Spacer(minLength: 0)
                statsLink
            }
            .foregroundStyle(.secondary)
        }
        #endif
    }

    private var addMenu: some View {
        Menu {
            if !destinations.isEmpty {
                Button("New Session", systemImage: "terminal") {
                    starting = NewSessionDestinations(choices: destinations)
                }
                signInAction
            }
            newFolderAction
            Button("Add Host", systemImage: "desktopcomputer") { adding = true }
            #if os(iOS)
            Button("Updates…", systemImage: "arrow.down.app") { showingShelf = true }
            #endif
            if states.values.contains(where: \.canGroupByProject) {
                Button(groupByProject ? "Show Flat List" : "Group by Project",
                       systemImage: "folder") { groupByProject.toggle() }
            }
            if let recentRestart {
                Button("Last Restart", systemImage: "clock.arrow.circlepath") { restartTarget = recentRestart }
            }
        } label: {
            Label(destinations.isEmpty ? "Add Host" : "New", systemImage: "plus.circle.fill")
                .font(.callout.weight(.semibold))
                #if os(macOS)
                .foregroundStyle(.primary)
                #endif
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .accessibilityIdentifier("terminal-add-menu")
        #else
        .accessibilityIdentifier("terminal-sidebar-menu")
        #endif
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New session, sign in to a tool, add a host and more")
        .accessibilityLabel(destinations.isEmpty ? "Add Host" : "New Session and More")
    }

    /// A link to the Device Stats of the host of the open session, or of the only host; a menu with several.
    @ViewBuilder private var statsLink: some View {
        let connected = hosts.filter { states[$0.id]?.problem == nil }
        let current = connected.first { $0.id == selection?.hostID } ?? (connected.count == 1 ? connected.first : nil)
        if let current {
            Button { showingStats = current } label: {
                Label("Stats", systemImage: "gauge.with.dots.needle.33percent").font(.callout)
                    #if os(macOS)
                    .labelStyle(.iconOnly)
                    #endif
            }
            .buttonStyle(.plain)
            .help("Device Stats for \(current.name)")
            .accessibilityLabel("Device Stats for \(current.name)")
            .accessibilityIdentifier("terminal-device-stats")
        } else if connected.count > 1 {
            Menu {
                ForEach(connected) { host in
                    Button(host.name, systemImage: host.displayIcon) { showingStats = host }
                }
            } label: {
                Label("Stats", systemImage: "gauge.with.dots.needle.33percent").font(.callout)
                    #if os(macOS)
                    .labelStyle(.iconOnly)
                    #endif
            }
            .menuIndicator(.hidden)
            .fixedSize()
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .accessibilityLabel("Device Stats")
            .accessibilityIdentifier("terminal-device-stats")
        }
    }

    /// The workspace with its overlays and window-level state; `body` adds the sheets. Two parts, so each type-checks.
    private var frame: some View {
        #if os(macOS)
        let workspace = macWorkspace
        #else
        let workspace = mobileWorkspace
        #endif
        return workspace
        .overlay {
            TerminalUsageBarLayer(controller: usageBar, model: usage, hosts: usageHosts,
                                  needsApproval: states.values.contains { $0.sessions.contains { $0.pending_approval != nil } }) {
                usageBarView(docked: false)
            }
        }
        .onChange(of: showingUsage || starting != nil || adding) { _, presented in
            if presented { usageBar.expanded = false }
        }
        .preferredColorScheme(.dark)
        .modifier(TerminalPalettePresenter(showing: $showingPalette, afterDismiss: $afterPalette,
                                           registry: paletteRegistry, recents: paletteRecents,
                                           commands: { paletteCommands }, run: runPalette, toggle: togglePalette))
        .onChange(of: selection) { _, selected in
            if selected != requestedInput { requestedInput = nil }
            if selected != nil { inboxOpen = false }
        }
        #if os(macOS)
        .focusedSceneValue(\.navigateTerminalSessions, navigateSessions)
        .focusedSceneValue(\.openTerminalPalette, togglePalette)
        .sheet(isPresented: $showingServerMode) {
            MacServerModeView(server: serverMode)
        }
        .onChange(of: serverMode.profile, initial: true) { _, profile in
            if let profile { registerLocalServer(profile) }
        }
        .onChange(of: serverMode.problem) { _, _ in
            Task { await refresh(hosts.filter(MacServerMode.manages)) }
        }
        .onChange(of: serverMode.incomingRequest) { _, request in
            if request != nil, !adding, starting == nil, restartTarget == nil, showingStats == nil, editingAppearance == nil, editingWakeRelay == nil {
                showingServerMode = true
            }
        }
        #endif
    }

    var body: some View {
        frame
        .sheet(isPresented: $adding) { AddTerminalHost { host, token in try add(host, token: token) } }
        .sheet(item: $showingStats, onDismiss: {
            editingAppearance = appearanceAfterStats
            appearanceAfterStats = nil
        }) { host in
            DeviceStatsView(host: host, stats: deviceStats[host.id], lastSeen: states[host.id]?.lastSeen,
                            edit: canEditAppearance(host) ? { showHostAppearanceAfterStats(host) } : nil)
        }
        .sheet(item: $editingWakeRelay) { host in
            TerminalWakeRelaySettings(host: host) { endpoint in
                var edited = savedHosts
                guard let index = edited.firstIndex(where: { $0.id == host.id }) else { return }
                edited[index].wakeRelayURL = endpoint
                stored = try JSONEncoder().encode(edited)
                wakeProblems[host.id] = nil
            }
        }
        .sheet(item: $editingAppearance) { host in
            TerminalHostAppearanceView(host: host) { appearance in
                let updated = try await TerminalHTTP.saveHostAppearance(appearance, on: host)
                inventoryRevision[host.id, default: 0] += 1
                states[host.id]?.sharedAppearance = updated
                saveInventory()
            }
        }
        .sheet(item: $settingUpAgents) { host in
            AgentSetupView(host: host, agents: states[host.id]?.agents ?? [], context: agentSetupContext(for: host))
        }
        .sheet(isPresented: $showingUsage, onDismiss: {
            afterUsage?()
            afterUsage = nil
        }) {
            TerminalUsagePanel(model: usage, hosts: usageHosts,
                               maySetUp: { states[$0.id]?.maySetupAgents == true },
                               setupSheet: { host in
                AnyView(AgentSetupView(host: host, agents: states[host.id]?.agents ?? [],
                                       context: agentSetupContext(for: host)))
            },
                               signIn: {
                afterUsage = {
                    let supported = destinations.filter { !$0.loginTools.isEmpty }
                    if !supported.isEmpty { starting = NewSessionDestinations(choices: supported, signIn: true) }
                }
            },
                               startSession: { host, agent, account in
                afterUsage = {
                    let startable = destinations
                    if !startable.isEmpty {
                        starting = NewSessionDestinations(choices: startable, preferredHost: host.id,
                                                          preset: AgentLaunch(tool: agent, account: account))
                    }
                }
            })
        }
        .sheet(item: $removingWorktree) { target in
            RemoveEndedWorktreeSheet(target: target) {
                states[target.host.id]?.recoverable?.removeAll { $0.id == target.session.id }
            }
        }
        .sheet(item: $starting) { menu in
            NewTerminalSession(destinations: menu.choices, preferredHost: menu.preferredHost,
                               recovery: menu.recovery, signIn: menu.signIn, preset: menu.preset,
                               openExisting: openExistingSession) { host, session in
                if let source = menu.recovery {
                    states[host.id]?.recoverable?.removeAll { $0.id == source.id }
                }
                didCreate(host, session)
            }
        }
        .sheet(item: $folderEdit) { edit in
            TerminalFolderNameSheet(edit: edit, shared: states[edit.hostID]?.sidebarShared == true) { name in
                saveFolder(edit, name: String(name.prefix(80)))
            }
        }
        .sheet(isPresented: $showingCrews) {
            TerminalCrewsPanel(agents: crewAgents,
                               change: { agent, role, board in try await changeCrew(agent, role: role, board: board) },
                               open: { agent in select(agent.session, on: agent.host) })
        }
        .sheet(item: $renameTarget) { target in
            RenameTerminalSession(host: target.host, session: target.session) { updated in
                inventoryRevision[target.host.id, default: 0] += 1
                if let index = states[target.host.id]?.sessions.firstIndex(where: { $0.stableIdentity == updated.stableIdentity }) {
                    states[target.host.id]?.sessions[index] = updated
                    saveInventory()
                }
            }
        }
        .sheet(item: $accountTarget) { target in
            ContinueOnAccountView(host: target.host, session: target.session,
                                  accounts: claudeAccounts(in: states[target.host.id])) { replacement in
                states[target.host.id]?.sessions.removeAll { $0.stableIdentity == target.session.stableIdentity }
                didCreate(target.host, replacement)
            }
        }
        .sheet(item: $moveTarget) { target in
            MoveSessionView(session: target.session, source: target.host,
                            targets: moveTargets(for: target.session, from: target.host), preferred: movePreferred,
                            moved: { replacement, destination, movedTo in
                if let index = states[target.host.id]?.sessions.firstIndex(where: { $0.stableIdentity == target.session.stableIdentity }) {
                    states[target.host.id]?.sessions[index].moved_to = movedTo
                }
                didCreate(destination, replacement)
            }, endSource: { removeWorktree, force in
                await endMovedSource(target, removeWorktree: removeWorktree, force: force)
            })
        }
        .sheet(item: $restartTarget) { target in
            RestartPaneView(host: target.host, terminal: target.session) { replacement in
                states[target.host.id]?.sessions.removeAll { $0.stableIdentity == target.session.stableIdentity }
                didCreate(target.host, replacement)
            }
        }
        .alert("Close Session?", isPresented: Binding(
            get: { closeTarget != nil }, set: { if !$0 { closeTarget = nil } }
        ), presenting: closeTarget) { target in
            Button("Cancel", role: .cancel) {}
            Button("Close Session", role: .destructive) { Task { await closeSession(target) } }
        } message: { target in
            if target.session.isNativeITerm {
                Text("This will close \(target.session.name) in iTerm2 and stop the process in that pane.")
            } else {
                Text("This will end \(target.session.name) on \(target.host.name), including all running processes in its terminal windows.")
            }
        }
        .alert("Hosts", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
        .onOpenURL { url in
            sessionLinkWork?.cancel()
            sessionLinkRequest = url
            sessionLinkWork = Task { await openSessionLink(url) }
        }
        #if os(macOS)
        .onChange(of: TerminalNotifications.shared.pendingOpen, initial: true) { _, _ in openNotificationTarget() }
        #endif
        .onChange(of: TerminalNotifications.shared.pendingAnswer, initial: true) { _, _ in answerNotificationRequest() }
        .onChange(of: TerminalNotifications.shared.pendingLimit, initial: true) { _, _ in answerLimitRequest() }
        .task(id: stored) {
            await restoreInventory()
            while !Task.isCancelled {
                await refresh(hosts)
                // A host that failed is tried again after 1, 2, 4 s… instead of waiting out the 8 s poll.
                let delay = healthBook.nextDelay(for: hosts.map(\.id))
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh(hosts) }
        }
        #endif
        .task(id: usageHosts.map(\.id)) {
            while !Task.isCancelled {
                await usage.refresh(usageHosts)
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
        #if os(iOS)
        .onChange(of: browserScenePhase) { _, phase in
            if phase == .active {
                Task { await refresh(hosts) }
                Task { await shelfUpdates.check() }
            }
        }
        .task { await shelfUpdates.check() }
        .sheet(isPresented: $showingShelf) { TerminalShelfSettings(updates: shelfUpdates) }
        #endif
    }

    private func parentLink(_ text: String) -> (name: String, open: () -> Void)? {
        guard let reference = TerminalSessionReference(text) else { return nil }
        for host in hosts where host.endpoint("attach") == reference.endpoint {
            guard let state = states[host.id],
                  let session = state.sessions.first(where: { $0.stableIdentity == reference.identity }),
                  state.canAttach(to: session) else { continue }
            return ("\(session.name) · \(host.name)", {
                select(session, on: host)
            })
        }
        return nil
    }

    private func taskLink(for session: TerminalSession, on host: TerminalHost) -> URL? {
        var address: URL?
        #if os(macOS)
        if MacServerMode.manages(host) {
            address = serverMode.remoteAddress ?? serverMode.profile?.lan_url
        }
        #endif
        return host.reference(to: session, at: address).flatMap(TerminalSessionReference.link(to:))
    }

    private func host(for reference: TerminalSessionReference) -> TerminalHost? {
        if let paired = hosts.first(where: { $0.endpoint("attach") == reference.endpoint }) { return paired }
        #if os(macOS)
        let localAddresses = [serverMode.remoteAddress, serverMode.profile?.lan_url].compactMap { $0 }
        if localAddresses.contains(where: {
            $0.appendingPathComponent("v1").appendingPathComponent("attach") == reference.endpoint
        }) {
            return hosts.first(where: MacServerMode.manages)
        }
        #endif
        return nil
    }

    /// Carries out an Approve or Decline tapped on a notification once the host's live inventory is known. A failure
    /// is never silent: it becomes a notification of its own with the reason.
    @MainActor private func answerNotificationRequest() {
        let notifications = TerminalNotifications.shared
        guard let request = notifications.pendingAnswer else { return }
        guard let host = hosts.first(where: { $0.id == request.hostID }) else {
            notifications.pendingAnswer = nil
            notifications.postAnswerFailure("This host is no longer paired.", sessionName: "Agents", hostName: "",
                                            hostID: request.hostID, identity: request.identity)
            return
        }
        guard let state = states[host.id], state.problem == nil else { return }
        notifications.pendingAnswer = nil
        guard let session = state.sessions.first(where: { $0.stableIdentity == request.identity }) else {
            notifications.postAnswerFailure("The session is no longer available.", sessionName: "Agents",
                                            hostName: host.name, hostID: host.id, identity: request.identity)
            return
        }
        Task { @MainActor in
            @MainActor func fail(_ reason: String) {
                notifications.postAnswerFailure(reason, sessionName: session.name, hostName: host.name,
                                                hostID: host.id, identity: session.stableIdentity)
            }
            guard state.canAttach(to: session) else { return fail("The session can’t be reached.") }
            guard let approval = session.pending_approval, approval.id == request.approvalID else {
                return fail("The request is no longer open.")
            }
            guard let choice = request.approve ? approval.allow : approval.deny else {
                return fail("This request doesn’t offer that choice.")
            }
            do {
                let updated = try await TerminalApprovalResponder.answer(session, on: host, approvalID: approval.id,
                                                                         choice: choice.id)
                if let index = states[host.id]?.sessions.firstIndex(where: { $0.stableIdentity == updated.stableIdentity }) {
                    states[host.id]?.sessions[index].pending_approval = updated.pending_approval
                    states[host.id]?.sessions[index].pending_questions = updated.pending_questions
                }
                notifications.clearApproval(hostID: host.id, identity: session.stableIdentity)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    #if os(macOS)
    /// Opens the session of a clicked notification once the host's live inventory is known.
    private func openNotificationTarget() {
        guard let request = TerminalNotifications.shared.pendingOpen else { return }
        guard let host = hosts.first(where: { $0.id == request.hostID }) else {
            TerminalNotifications.shared.pendingOpen = nil
            return
        }
        guard let state = states[host.id], state.problem == nil else { return }
        TerminalNotifications.shared.pendingOpen = nil
        guard let session = state.sessions.first(where: { $0.stableIdentity == request.identity }),
              state.canAttach(to: session) else {
            problem = "This session is no longer available on \(host.name)."
            return
        }
        if sidebarView == .favorites, !sidebarOrder.isFavorite(session, on: host.id) { sidebarView = .devices }
        select(session, on: host)
    }
    #endif

    private func openSessionLink(_ url: URL) async {
        defer {
            if !Task.isCancelled, sessionLinkRequest == url {
                sessionLinkRequest = nil
                sessionLinkWork = nil
            }
        }
        guard let reference = TerminalSessionReference(link: url) else {
            problem = "This session link is invalid."
            return
        }
        #if os(macOS)
        if host(for: reference) == nil { await serverMode.refreshRemoteAddress() }
        #endif
        guard !Task.isCancelled, sessionLinkRequest == url else { return }
        guard let host = host(for: reference) else {
            problem = "Pair this device with the host address used by the session link."
            return
        }
        do {
            #if os(macOS)
            if MacServerMode.manages(host), let profile = serverMode.profile {
                HostCredential.registerManaged(profile.token, for: host.id)
            }
            #endif
            let inventory = try await TerminalHTTP.inventory(on: host)
            guard !Task.isCancelled, sessionLinkRequest == url, hosts.contains(where: { $0.id == host.id }) else { return }
            guard let session = inventory.sessions.first(where: { $0.stableIdentity == reference.identity }),
                  inventory.errors[session.socket] == nil else {
                problem = "This session is no longer available on \(host.name)."
                return
            }
            inventoryRevision[host.id, default: 0] += 1
            applyInventory(inventory, hostID: host.id)
            if sidebarView == .favorites, !sidebarOrder.isFavorite(session, on: host.id) { sidebarView = .devices }
            select(session, on: host)
            saveInventory()
        } catch {
            if !Task.isCancelled, sessionLinkRequest == url { problem = error.localizedDescription }
        }
    }

    @ViewBuilder private func rows(for host: TerminalHost) -> some View {
        allRows(for: host)
    }

    @ViewBuilder private func allRows(for host: TerminalHost) -> some View {
        if let state = states[host.id] {
            sessionRows(on: host, state: state)
            hostRows(for: host, state: state)
        } else {
            ProgressView().controlSize(.small).terminalRowSurface()
        }
    }

    @ViewBuilder private func hostRows(for host: TerminalHost, state: HostViewState) -> some View {
        Group {
            if restoringHosts.contains(host.id) {
                ProgressView("Restoring sessions…").controlSize(.small)
            }
            if let restoreIssue = restoreProblems[host.id] {
                Text(restoreIssue).font(.caption).foregroundStyle(.orange)
            }
            if state.stale == true {
                Label("Updating…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("terminal-host-updating")
            }
            if let issue = state.problem {
                hostProblemCard(for: host, issue: issue, state: state)
                if let wakeIssue = wakeProblems[host.id] {
                    Text(wakeIssue).font(.caption).foregroundStyle(.orange)
                }
                #if os(macOS)
                if state.needsKeychainAccess == true {
                    Button("Allow Keychain Access", systemImage: "key") {
                        Task { await recoverKeychainAccess(on: host) }
                    }
                    .buttonStyle(.borderless)
                }
                #endif
            } else if !state.socketErrors.isEmpty {
                ForEach(state.socketErrors.keys.sorted(), id: \.self) { source in
                    if let issue = state.socketErrors[source] {
                        availabilityRow(issue, lastSeen: state.sourceLastSeen?[source])
                    }
                }
            } else {
                let recoverable = state.recoverable ?? []
                let interrupted = recoverable.filter { $0.interrupted_by_reboot == true }
                if let projects = state.projects, !interrupted.isEmpty {
                    recoveryMenu("Restore Previous Sessions", sessions: interrupted, host: host, projects: projects,
                                 offersRestoreAll: true)
                        .buttonStyle(.borderless)
                } else if state.sessions.isEmpty {
                    if let projects = state.projects, !recoverable.isEmpty {
                        recoveryMenu("Reopen a Recent Session", sessions: recoverable, host: host, projects: projects)
                            .buttonStyle(.borderless)
                    } else {
                        Text("No active sessions").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .terminalRowSurface()
    }

    /// One top-level entry of a host's sidebar: a folder with its sessions, or a session in none.
    private enum SidebarItem: Identifiable {
        case folder(TerminalSidebarFolder, [TerminalSession])
        case session(TerminalSession)

        var id: [String] {
            switch self {
            case .folder(let folder, _): folder.token
            case .session(let session): session.stableIdentity
            }
        }
    }

    private struct FolderEntry {
        let folder: TerminalSidebarFolder
        let sessions: [TerminalSession]
    }

    private struct HostLayout {
        var items: [SidebarItem] = []
        var folders: [FolderEntry] = []
        var ungrouped: [TerminalSession] = []
        /// Every folder and session of the host as one list, in saved order.
        var arrangement: [[String]] = []
    }

    private func hostLayout(on host: TerminalHost, state: HostViewState) -> HostLayout {
        let order = sidebarOrder
        let all = order.orderedSessions(state.sessions, on: host.id)
        var layout = HostLayout(arrangement: order.arrangement(of: all, on: host.id))
        let byID = Dictionary(all.map { ($0.stableIdentity, $0) }, uniquingKeysWith: { first, _ in first })
        let folders = Dictionary(order.folders(on: host.id).map { ($0.token, $0) }, uniquingKeysWith: { first, _ in first })
        var members: [UUID: [TerminalSession]] = [:]
        for token in layout.arrangement {
            guard let session = byID[token] else { continue }
            if let folder = order.folder(of: session, on: host.id) { members[folder, default: []].append(session) }
            else { layout.ungrouped.append(session) }
        }
        for token in layout.arrangement {
            if let folder = folders[token] {
                let sessions = members[folder.id, default: []]
                layout.folders.append(FolderEntry(folder: folder, sessions: sessions))
                layout.items.append(.folder(folder, sessions))
            } else if let session = byID[token], order.folder(of: session, on: host.id) == nil {
                layout.items.append(.session(session))
            }
        }
        return layout
    }

    @ViewBuilder private func sessionRows(on host: TerminalHost, state: HostViewState) -> some View {
        let layout = hostLayout(on: host, state: state)
        let byProject = groupByProject && state.canGroupByProject
        #if os(iOS)
        if sidebarReordering == .sessions && !layout.folders.isEmpty && !byProject {
            // Folders and ungrouped sessions are reordered as one list; what is inside a folder keeps its order.
            ForEach(layout.items) { item in
                switch item {
                case .folder(let folder, let sessions):
                    Label(folder.name, systemImage: "folder.fill")
                        .foregroundStyle(folder.color?.color ?? .primary)
                        .badge(sessions.count)
                        .listRowBackground(MobileTerminalTheme.surface)
                case .session(let session):
                    Label(session.name, systemImage: "terminal").listRowBackground(MobileTerminalTheme.surface)
                }
            }
            .onMove { offsets, destination in
                var moved = layout.items.map(\.id)
                moved.move(fromOffsets: offsets, toOffset: destination)
                updateSharedSidebar(on: host.id) { $0.setArrangement(moved, within: state.sessions, on: host.id) }
            }
        } else {
            sessionLists(layout, byProject: byProject, on: host, state: state)
        }
        #else
        sessionLists(layout, byProject: byProject, on: host, state: state)
        #endif
    }

    @ViewBuilder private func sessionLists(_ layout: HostLayout, byProject: Bool,
                                           on host: TerminalHost, state: HostViewState) -> some View {
        if layout.folders.isEmpty {
            projectOrFlatRows(layout.ungrouped, byProject: byProject, on: host, state: state)
        } else if byProject {
            // Folders stay on top; project grouping applies to the sessions in no folder.
            ForEach(layout.folders, id: \.folder.id) { entry in
                folderBlock(entry.folder, entry.sessions, on: host, state: state)
            }
            projectOrFlatRows(layout.ungrouped, byProject: true, on: host, state: state)
        } else {
            ForEach(layout.items) { item in
                switch item {
                case .folder(let folder, let sessions): folderBlock(folder, sessions, on: host, state: state)
                case .session(let session): sessionRowItem(session, in: layout.arrangement, on: host, state: state)
                }
            }
        }
    }

    @ViewBuilder private func projectOrFlatRows(_ sessions: [TerminalSession], byProject: Bool,
                                                on host: TerminalHost, state: HostViewState) -> some View {
        if byProject {
            let groups = Dictionary(grouping: sessions, by: \.projectID)
            sessionRows(groups[nil, default: []], on: host, state: state)
            ForEach(orderedProjectIDs(in: state, among: sessions), id: \.self) { id in
                let group = ProjectGroup(hostID: host.id, projectID: id)
                let members = groups[id, default: []]
                let collapsed = collapsedProjects.contains(group)
                #if os(macOS)
                // Every header and agent is a List row of its own (one tall row per group made the table keep stale heights);
                // the guide line is drawn per agent row so it still reads as one line.
                projectGroupHeader(group, name: state.projectName(for: id), sessions: members, collapsed: collapsed, state: state)
                    .padding(.bottom, collapsed || members.isEmpty ? TerminalSidebarMetrics.groupGap : TerminalSidebarMetrics.agentGap)
                if !collapsed {
                    sessionRows(members, on: host, state: state, inProjectGroup: true)
                }
                #else
                projectGroupHeader(group, name: state.projectName(for: id), sessions: members, collapsed: collapsed, state: state)
                if !collapsed {
                    sessionRows(members, on: host, state: state, inProjectGroup: true)
                }
                #endif
            }
        } else {
            sessionRows(sessions, on: host, state: state)
        }
    }

    /// A project group's row, drawn like a folder's (the system's disclosure row took a grey selection fill and, on iOS,
    /// the list's default row colour). It is a heading only: nothing is saved about it but whether it is collapsed.
    private func projectGroupHeader(_ group: ProjectGroup, name: String, sessions: [TerminalSession],
                                    collapsed: Bool, state: HostViewState) -> some View {
        let label = TerminalFolderLabel(folder: TerminalSidebarFolder(name: name, color: nil), count: sessions.count,
                                        rollup: folderRollup(sessions, state: state), collapsed: collapsed)
        let toggle = {
            if collapsed { collapsedProjects.remove(group) } else { collapsedProjects.insert(group) }
        }
        #if os(macOS)
        return Button(action: toggle) { label.font(.body.weight(.medium)) }
            .buttonStyle(TerminalSidebarRowStyle(selected: false, hovered: hoveredProjectGroup == group, tint: Theme.accent))
            .onHover { inside in
                if inside { hoveredProjectGroup = group }
                else if hoveredProjectGroup == group { hoveredProjectGroup = nil }
            }
            .modifier(TerminalPointerCursor())
            .padding(.leading, TerminalSidebarMetrics.base)
            .selectionDisabled()
            .accessibilityIdentifier("terminal-project-\(name)")
        #else
        return Button(action: toggle) { label.font(.body.weight(.medium)) }
            .buttonStyle(.plain)
            .listRowBackground(MobileTerminalTheme.surface)
            .accessibilityIdentifier("terminal-project-\(name)")
        #endif
    }

    private func sessionRows(_ sessions: [TerminalSession], on host: TerminalHost,
                             state: HostViewState, inProjectGroup: Bool = false, inFolder: Bool = false) -> some View {
        let arrangement = sidebarOrder.arrangement(of: state.sessions, on: host.id)
        return ForEach(sessions, id: \.stableIdentity) { target in
            sessionRowItem(target, in: arrangement, on: host, state: state,
                           inProjectGroup: inProjectGroup, inFolder: inFolder, listCount: sessions.count,
                           endsGroup: target.stableIdentity == sessions.last?.stableIdentity)
        }
        #if os(iOS)
        .onMove { offsets, destination in
            var moved = sessions
            moved.move(fromOffsets: offsets, toOffset: destination)
            saveSessionOrder(moved, on: host)
        }
        #endif
    }

    private func sessionRowItem(_ target: TerminalSession, in arrangement: [[String]], on host: TerminalHost,
                                state: HostViewState, inProjectGroup: Bool = false, inFolder: Bool = false,
                                listCount: Int = 2, endsGroup: Bool = false, device: String? = nil) -> some View {
        sessionWithSubagents(target, on: host, state: state, inProjectGroup: inProjectGroup,
                             inFolder: inFolder, groupOrder: arrangement, endsGroup: endsGroup, device: device)
        #if os(macOS)
            .selectionDisabled()
        #else
            .moveDisabled(listCount < 2)
            .listRowBackground(sessionRowBackground(target, on: host, state: state))
        #endif
    }

    // MARK: Folders

    private func folderRollup(_ sessions: [TerminalSession], state: HostViewState) -> TerminalFolderRollup {
        .of(sessions.map { session in
            let activity = state.canAttach(to: session) && !session.isLogin ? session.agentActivity : nil
            let reachable = state.canAttach(to: session)
            return (activity != nil && (session.approval(reachable: reachable) != nil
                                        || session.questions(reachable: reachable) != nil), activity?.state)
        })
    }

    @ViewBuilder private func folderBlock(_ folder: TerminalSidebarFolder, _ sessions: [TerminalSession],
                                          on host: TerminalHost, state: HostViewState) -> some View {
        let collapsed = sidebarOrder.collapsedFolders.contains(folder.id)
        #if os(macOS)
        folderHeader(folder, sessions: sessions, collapsed: collapsed, on: host, state: state)
            .padding(.bottom, collapsed || sessions.isEmpty ? TerminalSidebarMetrics.groupGap : TerminalSidebarMetrics.agentGap)
        if !collapsed {
            sessionRows(sessions, on: host, state: state, inFolder: true)
        }
        #else
        folderHeader(folder, sessions: sessions, collapsed: collapsed, on: host, state: state)
        if !collapsed {
            sessionRows(sessions, on: host, state: state, inFolder: true)
        }
        #endif
    }

    private func folderHeader(_ folder: TerminalSidebarFolder, sessions: [TerminalSession], collapsed: Bool,
                              on host: TerminalHost, state: HostViewState) -> some View {
        let label = TerminalFolderLabel(folder: folder, count: sessions.count,
                                        rollup: folderRollup(sessions, state: state), collapsed: collapsed)
        let toggle = { updateSidebarOrder { $0.toggleCollapsed(folder.id) } }
        let menu = TerminalFolderMenu(folder: folder,
                                      rename: { folderEdit = TerminalFolderEdit(hostID: host.id, folder: folder.id, name: folder.name) },
                                      recolor: { color in updateSharedSidebar(on: host.id) { $0.colorFolder(folder.id, color, on: host.id) } },
                                      delete: { updateSharedSidebar(on: host.id) { $0.deleteFolder(folder.id, on: host.id) } })
        #if os(macOS)
        let tint = folder.color?.color ?? Theme.accent
        let source = draggedFolder?.hostID == host.id ? draggedFolder?.folderID : nil
        let arrangement = sidebarOrder.arrangement(of: state.sessions, on: host.id)
        return Button(action: toggle) { label.font(.body.weight(.medium)) }
            .buttonStyle(TerminalSidebarRowStyle(selected: false, hovered: hoveredFolder == folder.id, tint: tint))
            .onHover { inside in
                if inside { hoveredFolder = folder.id }
                else if hoveredFolder == folder.id { hoveredFolder = nil }
            }
            .modifier(TerminalPointerCursor())
            .contextMenu { menu }
            .padding(.leading, TerminalSidebarMetrics.base)
            .selectionDisabled()
            .accessibilityIdentifier("terminal-folder-\(folder.name)")
            .modifier(TerminalSidebarDrag(type: TerminalSidebarFolderDrag.type,
                                          item: TerminalSidebarFolderDrag(hostID: host.id, folderID: folder.id),
                                          title: folder.name, icon: "folder.fill", tint: folder.color?.color ?? .primary,
                                          enabled: true) {
                draggedFolder = TerminalSidebarFolderDrag(hostID: host.id, folderID: folder.id)
            })
            .modifier(TerminalFolderDrop(
                tint: tint,
                folderEdge: insertionEdge(source.map { TerminalSidebarOrder.token($0) }, onto: folder.token, in: arrangement),
                moveSession: { dragged in
                    moveSession(dragged, into: folder.id, on: host)
                    draggedSession = nil
                },
                moveFolder: { dragged in
                    placeFolder(dragged, onto: folder.token, on: host)
                    draggedFolder = nil
                }))
        #else
        return Button(action: toggle) { label.font(.body.weight(.medium)) }
            .buttonStyle(.plain)
            .contextMenu { menu }
            .listRowBackground(MobileTerminalTheme.surface)
            .accessibilityIdentifier("terminal-folder-\(folder.name)")
        #endif
    }

    private func saveFolder(_ edit: TerminalFolderEdit, name: String) {
        if let folder = edit.folder {
            updateSharedSidebar(on: edit.hostID) { $0.renameFolder(folder, to: name, on: edit.hostID) }
            return
        }
        let moving = edit.moving
        updateSharedSidebar(on: edit.hostID) { order in
            let folder = order.addFolder(named: name, on: edit.hostID)
            if let session = moving { order.assign(session, to: folder, on: edit.hostID) }
        }
    }

    private func moveSession(_ session: TerminalSession, to folder: UUID?, on host: TerminalHost) {
        updateSharedSidebar(on: host.id) { $0.assign(session, to: folder, on: host.id) }
    }

    @ViewBuilder private func moveToFolderMenu(_ session: TerminalSession, on host: TerminalHost) -> some View {
        let order = sidebarOrder
        let folders = order.folders(on: host.id)
        let current = order.folder(of: session, on: host.id)
        Menu("Move to Folder", systemImage: "folder") {
            ForEach(folders) { folder in
                Button {
                    moveSession(session, to: folder.id, on: host)
                } label: {
                    Label(folder.name, systemImage: current == folder.id ? "checkmark" : "folder")
                }
            }
            if !folders.isEmpty { Divider() }
            Button("New Folder…", systemImage: "folder.badge.plus") {
                folderEdit = TerminalFolderEdit(hostID: host.id, moving: session)
            }
            if current != nil {
                Button("Remove from Folder", systemImage: "arrow.up.left.square") {
                    moveSession(session, to: nil, on: host)
                }
            }
        }
    }

    #if os(iOS)
    /// The selected row takes its agent's colour (the accent when it has none), in place of the system's grey.
    private func sessionRowBackground(_ target: TerminalSession, on host: TerminalHost, state: HostViewState) -> Color {
        guard selection == SessionSelection(hostID: host.id, session: target) else { return MobileTerminalTheme.surface }
        let name = state.canAttach(to: target) && !target.isLogin ? target.agentActivity?.name : nil
        return (name?.tint ?? MobileTerminalTheme.accent).opacity(0.26)
    }
    #endif

    private func sessionWithSubagents(_ target: TerminalSession, on host: TerminalHost, state: HostViewState,
                                      inProjectGroup: Bool, inFolder: Bool, groupOrder: [[String]],
                                      endsGroup: Bool = false, device: String? = nil) -> some View {
        let key = SessionSelection(hostID: host.id, session: target)
        let activity = state.canAttach(to: target) && !target.isLogin ? target.agentActivity : nil
        let expanded = expandedSubagents.contains(key)
        #if os(macOS)
        // A folder's sessions step in so their icons sit in the column of the folder's icon; loose ones align with folders.
        let indent = TerminalSidebarMetrics.indent(nested: inFolder || inProjectGroup)
        #endif
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                sessionRow(target, on: host, state: state, inProjectGroup: inProjectGroup, inFolder: inFolder,
                           groupOrder: groupOrder, device: device)
                if let activity, let summary = activity.subagentsLabel {
                    if activity.roster.isEmpty {
                        subagentCount(activity).accessibilityLabel(summary)
                    } else {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                if expanded { expandedSubagents.remove(key) }
                                else { expandedSubagents.insert(key) }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                subagentCount(activity)
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 8, weight: .semibold))
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(expanded ? "Collapse subagents" : "Expand subagents")
                        .accessibilityValue(summary)
                    }
                }
            }
            if expanded, let activity {
                ForEach(TerminalSubagentOrder.rows(activity.roster)) { row in
                    Label {
                        HStack(spacing: 6) {
                            TerminalSubagentText(agent: row.agent)
                            Spacer(minLength: 4)
                            Text(row.agent.statusLabel).lineLimit(1)
                        }
                    } icon: {
                        Image(systemName: row.agent.statusIcon)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    #if os(macOS)
                    // One step in from the agent's own row, then one more per level.
                    .padding(.leading, TerminalSidebarMetrics.rowPadding + TerminalSidebarMetrics.step * CGFloat(row.depth + 1))
                    #else
                    .padding(.leading, 27 + CGFloat(row.depth) * 14)
                    #endif
                    .padding(.trailing, 5)
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.agent.accessibilitySummary)
                }
            }
        }
        #if os(macOS)
        .padding(.leading, indent)
        .padding(.bottom, inFolder || inProjectGroup
                 ? TerminalSidebarMetrics.agentGap + (endsGroup ? TerminalSidebarMetrics.groupGap : 0) : 0)
        .modifier(TerminalSidebarGuide(active: inFolder || inProjectGroup))
        #endif
    }

    private func subagentCount(_ activity: TerminalAgentActivity) -> some View {
        Label("\(activity.subagentCount)", systemImage: "person.2")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private func orderedSessions(on host: TerminalHost, state: HostViewState) -> [TerminalSession] {
        sidebarOrder.orderedSessions(state.sessions, on: host.id)
    }

    private func updateSidebarOrder(_ update: (inout TerminalSidebarOrder) -> Void) {
        var order = sidebarOrder
        update(&order)
        if let data = try? JSONEncoder().encode(order) {
            #if os(macOS)
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
                storedSidebarOrder = data
            }
            #else
            storedSidebarOrder = data
            #endif
        }
    }

    // MARK: Sharing the sidebar through the host

    /// A change to what the host shares (folders, members, colour, order). With a host that stores the layout it is
    /// applied here at once and then written to the host; if that fails it is taken back. On an older host it only
    /// changes this device.
    private func updateSharedSidebar(on hostID: UUID, _ update: @escaping (inout TerminalSidebarOrder) -> Void) {
        guard states[hostID]?.sidebarShared == true, sidebarBase[hostID] != nil else {
            updateSidebarOrder(update)
            return
        }
        guard states[hostID]?.sidebarMayEdit != false else {
            problem = "This device can only look at the sidebar this host shares. Ask the host's owner to let it control sessions."
            return
        }
        sidebarPending[hostID, default: []].append(PendingSidebarEdit(apply: update))
        rebuildSidebar(hostID)
        flushSidebar(hostID)
    }

    /// Shows the host's confirmed layout with the edits still waiting on top of it.
    private func rebuildSidebar(_ hostID: UUID) {
        guard let base = sidebarBase[hostID] else { return }
        let pending = sidebarPending[hostID] ?? []
        updateSidebarOrder { order in
            order.adopt(base, on: hostID)
            for edit in pending { edit.apply(&order) }
        }
    }

    /// The host's layout arrived with the inventory. Another device's change shows up here on the next refresh.
    private func receiveSidebar(_ remote: TerminalRemoteSidebar, hostID: UUID) {
        let firstContact = sidebarBase[hostID] == nil
        let changed = firstContact || sidebarBase[hostID]?.revision != remote.revision
        if changed { sidebarBase[hostID] = remote }
        let order = sidebarOrder
        if firstContact, !order.migratedHosts.contains(hostID) {
            // Folders made on this device before the host stored them join the host's, without duplicates.
            let legacy = order.remoteLayout(on: hostID)
            if remote.may_edit != false, !legacy.folders.isEmpty || !legacy.order.isEmpty {
                var edit = PendingSidebarEdit(apply: { $0.merge(legacy: legacy, on: hostID) })
                edit.migration = true
                sidebarPending[hostID, default: []].append(edit)
            } else if remote.may_edit != false {
                updateSidebarOrder { $0.migratedHosts.insert(hostID) }
            }
        }
        if changed || !(sidebarPending[hostID] ?? []).isEmpty { rebuildSidebar(hostID) }
        flushSidebar(hostID)
    }

    private func flushSidebar(_ hostID: UUID) {
        guard !sidebarFlushing.contains(hostID), !(sidebarPending[hostID] ?? []).isEmpty,
              let host = hosts.first(where: { $0.id == hostID }) else { return }
        sidebarFlushing.insert(hostID)
        Task { @MainActor in
            defer { sidebarFlushing.remove(hostID) }
            var conflicts = 0
            while let batch = sidebarPending[hostID], !batch.isEmpty, var layout = sidebarBase[hostID] {
                let sent = Set(batch.map(\.id))
                var attempt = TerminalSidebarOrder()
                attempt.adopt(layout, on: hostID)
                for edit in batch { edit.apply(&attempt) }
                let revision = layout.revision
                layout = attempt.remoteLayout(on: hostID)
                layout.revision = revision
                do {
                    switch try await TerminalHTTP.saveSidebar(layout, on: host) {
                    case .saved(let saved):
                        sidebarBase[hostID] = saved
                        sidebarPending[hostID]?.removeAll { sent.contains($0.id) }
                        if batch.contains(where: \.migration) { updateSidebarOrder { $0.migratedHosts.insert(hostID) } }
                    case .conflict(let current):
                        // Another device changed the sidebar first: apply these edits to what it has and try again.
                        conflicts += 1
                        guard conflicts < 6 else { throw TerminalHostError.detail("The sidebar keeps changing on another device.") }
                        sidebarBase[hostID] = current
                    }
                } catch {
                    sidebarPending[hostID] = nil
                    rebuildSidebar(hostID)
                    problem = "The sidebar change was not saved: \(error.localizedDescription)"
                    return
                }
                rebuildSidebar(hostID)
            }
        }
    }

    private func saveSessionOrder(_ moved: [TerminalSession], on host: TerminalHost) {
        guard let state = states[host.id] else { return }
        let all = orderedSessions(on: host, state: state)
        let available = Set(all.map(\.stableIdentity))
        let live = moved.filter { available.contains($0.stableIdentity) }
        updateSharedSidebar(on: host.id) { $0.setSessions(live, within: all, on: host.id) }
    }

    private func moveDevices(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        var order = hosts.map(\.id)
        order.move(fromOffsets: offsets, toOffset: destination)
        updateSidebarOrder { $0.devices = order }
    }

    private func orderedProjectIDs(in state: HostViewState, among sessions: [TerminalSession]? = nil) -> [String] {
        Set((sessions ?? state.sessions).compactMap(\.projectID)).sorted {
            let order = state.projectName(for: $0).localizedStandardCompare(state.projectName(for: $1))
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
    }

    #if os(macOS)
    private func insertionEdge<ID: Equatable>(_ source: ID?, onto target: ID, in order: [ID]) -> VerticalEdge? {
        guard let source, source != target, let from = order.firstIndex(of: source),
              let to = order.firstIndex(of: target) else { return nil }
        return from < to ? .bottom : .top
    }

    private func dropDevice(_ source: UUID, onto target: UUID) {
        let order = hosts.map(\.id)
        guard source != target, let from = order.firstIndex(of: source),
              let to = order.firstIndex(of: target) else { return }
        moveDevices(fromOffsets: IndexSet(integer: from), toOffset: from < to ? to + 1 : to)
    }

    /// A session dropped on another row takes that row's place in the host's order and joins its folder (or none).
    private func dropSession(_ source: TerminalSidebarSessionDrag, onto target: TerminalSession, on host: TerminalHost) {
        guard source.hostID == host.id, source.sessionID != target.stableIdentity, let state = states[host.id],
              let dragged = state.sessions.first(where: { $0.stableIdentity == source.sessionID }) else { return }
        let all = orderedSessions(on: host, state: state)
        let grouping = sidebarView == .devices
        updateSharedSidebar(on: host.id) { order in
            order.place(source.sessionID, onto: target.stableIdentity, within: all, on: host.id)
            // The favourites list shows no folders, so reordering there leaves folders alone.
            if grouping { order.assign(dragged, to: order.folder(of: target, on: host.id), on: host.id) }
        }
    }

    private func moveSession(_ source: TerminalSidebarSessionDrag, into folder: UUID, on host: TerminalHost) {
        guard source.hostID == host.id, let dragged = states[host.id]?.sessions.first(where: { $0.stableIdentity == source.sessionID })
        else { return }
        moveSession(dragged, to: folder, on: host)
    }

    private func removeFromFolder(_ source: TerminalSidebarSessionDrag, on host: TerminalHost) {
        guard source.hostID == host.id, let dragged = states[host.id]?.sessions.first(where: { $0.stableIdentity == source.sessionID })
        else { return }
        moveSession(dragged, to: nil, on: host)
    }

    private func placeFolder(_ source: TerminalSidebarFolderDrag, onto target: [String], on host: TerminalHost) {
        guard source.hostID == host.id, let state = states[host.id] else { return }
        updateSharedSidebar(on: host.id) {
            $0.place(TerminalSidebarOrder.token(source.folderID), onto: target, within: state.sessions, on: host.id)
        }
    }

    private func navigateSessions(_ offset: Int) {
        guard !adding, !showingServerMode, starting == nil, restartTarget == nil,
              renameTarget == nil, closeTarget == nil, showingStats == nil, editingAppearance == nil, editingWakeRelay == nil else { return }
        let targets = sidebarView != .devices ? flatEntries.filter { states[$0.host.id]?.canAttach(to: $0.session) == true }
            .map { ($0.host, $0.session) } : hosts.flatMap { host -> [(TerminalHost, TerminalSession)] in
            guard !collapsed.contains(host.id), let state = states[host.id] else { return [] }
            var sessions = orderedSessions(on: host, state: state)
            do {
                // The order the sidebar shows: folders (collapsed ones hide their sessions), then the rest.
                let layout = hostLayout(on: host, state: state)
                let collapsedFolders = sidebarOrder.collapsedFolders
                var ungrouped = layout.ungrouped
                if groupByProject && state.canGroupByProject {
                    let grouped = Dictionary(grouping: ungrouped, by: \.projectID)
                    ungrouped = grouped[nil, default: []]
                    for project in orderedProjectIDs(in: state, among: layout.ungrouped)
                        where !collapsedProjects.contains(ProjectGroup(hostID: host.id, projectID: project)) {
                        ungrouped += grouped[project, default: []]
                    }
                    sessions = layout.folders.filter { !collapsedFolders.contains($0.folder.id) }.flatMap(\.sessions) + ungrouped
                } else {
                    sessions = layout.items.flatMap { item -> [TerminalSession] in
                        switch item {
                        case .folder(let folder, let inside): collapsedFolders.contains(folder.id) ? [] : inside
                        case .session(let session): [session]
                        }
                    }
                }
            }
            return sessions.filter { state.canAttach(to: $0) }.map { (host, $0) }
        }
        guard !targets.isEmpty else { return }
        let index: Int
        if let current = targets.firstIndex(where: { SessionSelection(hostID: $0.0.id, session: $0.1) == selection }) {
            index = (current + offset + targets.count) % targets.count
        } else {
            index = offset > 0 ? 0 : targets.count - 1
        }
        select(targets[index].1, on: targets[index].0)
    }
    #endif

    /// `device` names the session's device in a list that mixes devices (Recent, A to Z, Favorites).
    private func sessionRow(_ target: TerminalSession, on host: TerminalHost, state: HostViewState,
                            inProjectGroup: Bool, inFolder: Bool, groupOrder: [[String]], device: String? = nil) -> some View {
        let projectName = inProjectGroup ? nil : target.projectID.map { state.projectName(for: $0) }
        let windows = target.windows == 1 ? "1 window" : "\(target.windows) windows"
        let subtitle = target.isNativeITerm ? "iTerm2 pane · Live preview" :
            projectName ?? "\(windows) · \(target.clients) attached"
        let activity = state.canAttach(to: target) && !target.isLogin ? target.agentActivity : nil
        let needsApproval = activity != nil && target.approval(reachable: state.canAttach(to: target)) != nil
        let needsAnswer = !needsApproval && activity != nil && target.questions(reachable: state.canAttach(to: target)) != nil
        let workingOn = activity != nil ? target.workingOn : nil
        #if os(macOS)
        let row = SessionSelection(hostID: host.id, session: target)
        let isSelected = selection == row
        let dragItem = TerminalSidebarSessionDrag(hostID: host.id, sessionID: target.stableIdentity)
        let dragSource = draggedSession?.hostID == host.id ? draggedSession?.sessionID : nil
        let tint = activity?.name?.tint ?? Theme.accent
        let loading = connectingSessions.contains(row) || switchingAccounts.contains(row)
        let open = state.canOpen(target)
        var spokenParts: [String] = loading ? ["Connecting"] : []
        if let activity { spokenParts += [activity.name?.label, activity.state?.label ?? "Status not reported"].compactMap { $0 } }
        if needsApproval { spokenParts.append("Needs approval") }
        if needsAnswer { spokenParts.append("Needs answer") }
        if let workingOn { spokenParts.append("Working on \(workingOn)") }
        if let queued = target.pending_account_switch { spokenParts.append("Switching to \(queued.to_title ?? "another account") after this task") }
        if activity != nil, let mode = target.agentPermissionLabel, target.supportsAgentMode { spokenParts.append("Permission mode \(mode)") }
        if let branch = target.branch { spokenParts.append((target.worktree == true ? "Worktree branch " : "Branch ") + branch) }
        let spoken = spokenParts.joined(separator: " · ")
        let showBranch = hoveredSession == row && target.branch != nil
        return Button {
            select(target, on: host)
        } label: {
            HStack(spacing: TerminalSidebarMetrics.gap) {
                if let name = activity?.name {
                    TerminalAgentMark(name: name, size: 17)
                        .frame(width: TerminalSidebarMetrics.icon, height: TerminalSidebarMetrics.icon)
                } else {
                    Image(systemName: "terminal").foregroundStyle(Theme.accent)
                        .frame(width: TerminalSidebarMetrics.icon, height: TerminalSidebarMetrics.icon)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(target.name).font(.body).lineLimit(1)
                    // What the agent is working on: one line, only when the host reports it, so a row without it keeps its height.
                    // In a list that mixes devices the line starts with the device.
                    if let line = Self.rowDetail(device: device, workingOn: workingOn) {
                        Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                // The branch (and the worktree mark) shows only while the pointer is on the row.
                if showBranch, let branch = target.branch {
                    TerminalBranchLabel(branch: branch, worktree: target.worktree == true)
                        .frame(maxWidth: 110, alignment: .trailing)
                        .transition(.opacity)
                }
                if loading { TerminalRowSpinner() }
                if let crew = target.crew { TerminalCrewBadge(crew: crew) }
                if activity != nil { TerminalAgentModeBadge(session: target) }
                if let queued = target.pending_account_switch {
                    Image(systemName: "clock.arrow.circlepath").font(.caption).foregroundStyle(.secondary)
                        .help("Will continue on \(queued.to_title ?? "another account") when the task is done")
                        .accessibilityHidden(true)
                }
                if needsApproval {
                    TerminalApprovalBadge(selected: isSelected)
                } else if needsAnswer {
                    TerminalQuestionsBadge(selected: isSelected)
                } else if let activity {
                    TerminalSidebarAgentStatus(activity: activity, selected: isSelected)
                }
            }
        }
        .buttonStyle(TerminalSidebarRowStyle(selected: isSelected, hovered: hoveredSession == row && open, tint: tint))
        .disabled(!open)
        .onHover { inside in
            if inside { hoveredSession = row }
            else if hoveredSession == row { hoveredSession = nil }
        }
        .modifier(TerminalPointerCursor())
        .help(open ? (state.issue(for: target).map { "\($0) Click to try anyway." } ?? sessionHelp(target, workingOn: workingOn)) : (state.socketErrors[target.socket] ?? ""))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(target.name)
        .accessibilityValue(spoken)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("terminal-session-\(target.name)")
        .contextMenu {
            sessionActions(target, host: host, state: state)
            moveToFolderMenu(target, on: host)
            favoriteAction(target, on: host)
        }
        .foregroundStyle(open ? .primary : .secondary)
        .modifier(TerminalSidebarDrag(type: TerminalSidebarSessionDrag.type, item: dragItem,
                                      title: target.name, icon: "terminal", tint: .primary, enabled: groupOrder.count > 1) {
            draggedSession = dragItem
        })
        .modifier(TerminalSidebarDrop(type: TerminalSidebarSessionDrag.type,
                                      edge: insertionEdge(dragSource, onto: target.stableIdentity, in: groupOrder)) {
            (source: TerminalSidebarSessionDrag) in
            dropSession(source, onto: target, on: host)
            draggedSession = nil
        })
        .modifier(TerminalSidebarDrop(type: TerminalSidebarFolderDrag.type,
                                      edge: inFolder ? nil : insertionEdge(draggedFolder?.hostID == host.id
                                                                            ? draggedFolder.map { TerminalSidebarOrder.token($0.folderID) } : nil,
                                                                            onto: target.stableIdentity, in: groupOrder)) {
            (source: TerminalSidebarFolderDrag) in
            placeFolder(source, onto: target.stableIdentity, on: host)
            draggedFolder = nil
        })
        #else
        let row = SessionSelection(hostID: host.id, session: target)
        let loading = connectingSessions.contains(row) || switchingAccounts.contains(row)
        var spoken: [String] = loading ? ["Connecting"] : []
        if let activity { spoken += [activity.name?.label, activity.state?.label ?? "Status not reported"].compactMap { $0 } }
        if needsApproval { spoken.append("Needs approval") }
        if needsAnswer { spoken.append("Needs answer") }
        if let workingOn { spoken.append("Working on \(workingOn)") }
        if let queued = target.pending_account_switch { spoken.append("Switching to \(queued.to_title ?? "another account") after this task") }
        if activity != nil, let mode = target.agentPermissionLabel, target.supportsAgentMode { spoken.append("Permission mode \(mode)") }
        if let branch = target.branch { spoken.append((target.worktree == true ? "Worktree branch " : "Branch ") + branch) }
        let spokenValue = spoken.joined(separator: " · ")
        return NavigationLink(value: row) {
            HStack(spacing: 11) {
                if inFolder || inProjectGroup { Color.clear.frame(width: 22, height: 1).accessibilityHidden(true) }
                if let name = activity?.name {
                    TerminalAgentMark(name: name, size: 34)
                } else {
                    Image(systemName: "terminal")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(MobileTerminalTheme.accent)
                        .frame(width: 34, height: 34)
                        .background(MobileTerminalTheme.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(target.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let line = Self.rowDetail(device: device, workingOn: workingOn) {
                        Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                    if let activity {
                        HStack(spacing: 6) {
                            if needsApproval { TerminalApprovalBadge() }
                            else if needsAnswer { TerminalQuestionsBadge() }
                            else { TerminalSidebarAgentStatus(activity: activity) }
                            TerminalAgentModeBadge(session: target)
                            if target.pending_account_switch != nil {
                                Image(systemName: "clock.arrow.circlepath").font(.caption2).foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                    } else {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if loading {
                    Spacer(minLength: 4)
                    TerminalRowSpinner()
                }
            }
            .accessibilityValue(spokenValue)
            .padding(.vertical, 4)
        }
        .accessibilityIdentifier("terminal-session-\(target.name)")
        .contextMenu {
            if let branch = target.branch {
                Section {
                    Label(branch, systemImage: target.worktree == true ? "arrow.triangle.branch" : "point.3.connected.trianglepath.dotted")
                }
            }
            sessionActions(target, host: host, state: state)
            moveToFolderMenu(target, on: host)
            favoriteAction(target, on: host)
        }
        .disabled(!state.canOpen(target))
        #endif
    }

    /// The row's second line: the device (in a list that mixes devices), then what the agent is working on.
    private static func rowDetail(device: String?, workingOn: String?) -> String? {
        let parts = [device, workingOn].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The row's tooltip: where the session is, and its permission mode.
    private func sessionHelp(_ session: TerminalSession, workingOn: String? = nil) -> String {
        var parts: [String] = []
        if let workingOn { parts.append([workingOn, session.workingOnSourceLabel].compactMap { $0 }.joined(separator: " — ")) }
        if let branch = session.branch { parts.append((session.worktree == true ? "Worktree branch " : "Branch ") + branch) }
        if session.supportsAgentMode, let mode = session.agentPermissionLabel { parts.append("Permission mode: \(mode)") }
        return parts.joined(separator: "\n")
    }

    private func canRename(_ session: TerminalSession, in state: HostViewState) -> Bool {
        state.sessionRename == true && state.canAttach(to: session) && !session.isLogin
    }

    /// Every other host, with the reason it cannot take this session (nil when it can).
    private func moveTargets(for session: TerminalSession, from source: TerminalHost) -> [TerminalMoveTarget] {
        let agent = session.agentActivity?.name
        return hosts.filter { $0.id != source.id }.map { host in
            guard let state = states[host.id], state.lastSeen != nil, state.problem == nil else {
                return TerminalMoveTarget(host: host, reason: "Not connected")
            }
            if state.sessionMove == nil {
                return TerminalMoveTarget(host: host, reason: "Update Agents on this host to move sessions to it")
            }
            if state.sessionMove == false {
                return TerminalMoveTarget(host: host, reason: "This device cannot control sessions on this host")
            }
            if let agent, let agents = state.agents, !agents.contains(where: { $0.id == agent.rawValue }) {
                return TerminalMoveTarget(host: host, reason: "\(agent.label) is not installed on this host")
            }
            return TerminalMoveTarget(host: host, reason: nil)
        }
    }

    /// The host's options for the agent running in a session, with its feature flags.
    private func agentOption(for session: TerminalSession, in state: HostViewState) -> TerminalAgentOption? {
        session.agentActivity?.name.flatMap { name in state.agents?.first { $0.id == name.rawValue } }
    }

    /// Whether the open session could be moved to some host, judged from what this device knows. The host decides.
    private func canMove(_ session: TerminalSession, from host: TerminalHost, in state: HostViewState) -> Bool {
        session.offersMove(options: agentOption(for: session, in: state)) && state.sessionMove == true && state.canAttach(to: session)
    }

    private func endMovedSource(_ target: SessionTarget, removeWorktree: Bool, force: Bool) async -> MoveEndOutcome {
        do {
            if removeWorktree {
                let outcome = try await TerminalHTTP.removeWorktree(of: target.session, on: target.host, force: force,
                                                                    deleteBranch: false, confirmUnpushed: false)
                if case .needsConfirmation(let refusal) = outcome { return .needsForce(refusal.message) }
            } else {
                try await TerminalHTTP.closeSession(target.session, on: target.host)
            }
            updateSharedSidebar(on: target.host.id) { $0.forget(target.session, on: target.host.id) }
            inventoryRevision[target.host.id, default: 0] += 1
            states[target.host.id]?.sessions.removeAll { $0.stableIdentity == target.session.stableIdentity }
            if selection == SessionSelection(hostID: target.host.id, session: target.session) { detachSelection() }
            saveInventory()
            await refresh([target.host])
            return .ended
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// A limit offer was answered from the banner or a notification: a switch replaces the session (the host keeps its
    /// place in the sidebar), "Not Now" hides the offer until the limit resets.
    /// Continues the session on another account of its agent. The host checks again that it is idle and ours to move.
    @MainActor private func switchAccount(_ session: TerminalSession, on host: TerminalHost, to account: String) {
        let row = SessionSelection(hostID: host.id, session: session)
        guard !switchingAccounts.contains(row) else { return }
        switchingAccounts.insert(row)
        Task { @MainActor in
            defer { switchingAccounts.remove(row) }
            do {
                let result = try await TerminalHTTP.switchAccount(session, on: host, to: account)
                if result.queued == true {
                    // Nothing moved: the host switches when the task is done. Show it until the next inventory says so itself.
                    setQueuedSwitch(result.pending_account_switch, for: session, on: host)
                    return
                }
                guard var replacement = result.session else { return }
                // The notice the new session shows until the next inventory brings the host's own.
                replacement.account_switch = TerminalAccountSwitch(
                    from: result.from ?? session.account ?? "", to: result.to ?? account, window: nil,
                    at: Date.now.timeIntervalSince1970, kind: "manual", from_title: result.from_title,
                    to_title: result.to_title)
                applyLimitAnswer(.switched(replacement), to: session, on: host)
                if result.shared_login == true {
                    problem = "\(result.to_title ?? "That account") is signed in as the same person as \(result.from_title ?? "the previous account"), so they share one usage limit."
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    @MainActor private func setQueuedSwitch(_ queued: TerminalPendingAccountSwitch?, for session: TerminalSession,
                                            on host: TerminalHost) {
        guard let index = states[host.id]?.sessions.firstIndex(where: { $0.stableIdentity == session.stableIdentity }) else { return }
        inventoryRevision[host.id, default: 0] += 1
        states[host.id]?.sessions[index].pending_account_switch = queued
        saveInventory()
    }

    /// Cancels a switch queued while the agent was working.
    @MainActor private func cancelQueuedSwitch(_ session: TerminalSession, on host: TerminalHost) {
        Task { @MainActor in
            do {
                try await TerminalHTTP.cancelQueuedAccountSwitch(session, on: host)
                setQueuedSwitch(nil, for: session, on: host)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    @MainActor private func applyLimitAnswer(_ answer: TerminalLimitAnswer, to session: TerminalSession, on host: TerminalHost) {
        switch answer {
        case .switched(let replacement):
            states[host.id]?.sessions.removeAll { $0.stableIdentity == session.stableIdentity }
            TerminalNotifications.shared.clearLimit(hostID: host.id, identity: session.stableIdentity)
            didCreate(host, replacement)
        case .dismissed:
            if let index = states[host.id]?.sessions.firstIndex(where: { $0.stableIdentity == session.stableIdentity }) {
                inventoryRevision[host.id, default: 0] += 1
                states[host.id]?.sessions[index].limit_switch?.state = "dismissed"
                saveInventory()
            }
            TerminalNotifications.shared.clearLimit(hostID: host.id, identity: session.stableIdentity)
        }
    }

    /// Carries out Switch or Not Now tapped on a limit notification, once the host's live inventory is known.
    @MainActor private func answerLimitRequest() {
        let notifications = TerminalNotifications.shared
        guard let request = notifications.pendingLimit else { return }
        guard let host = hosts.first(where: { $0.id == request.hostID }) else {
            notifications.pendingLimit = nil
            return
        }
        guard let state = states[host.id], state.problem == nil else { return }
        notifications.pendingLimit = nil
        guard let session = state.sessions.first(where: { $0.stableIdentity == request.identity }),
              state.canAttach(to: session), session.limit_switch?.state == "offer" else {
            notifications.postAnswerFailure("The offer is no longer open.", sessionName: "Agents", hostName: host.name,
                                            hostID: host.id, identity: request.identity)
            return
        }
        Task { @MainActor in
            do {
                let answer = try await TerminalHTTP.answerLimitSwitch(session, on: host, switchNow: request.switchNow)
                applyLimitAnswer(answer, to: session, on: host)
            } catch {
                notifications.postAnswerFailure(error.localizedDescription, sessionName: session.name,
                                                hostName: host.name, hostID: host.id, identity: session.stableIdentity)
            }
        }
    }

    private func claudeAccounts(in state: HostViewState?) -> [TerminalAgentAccount] {
        state?.agents?.first { $0.id == "claude" }?.accounts ?? []
    }

    private func canContinueOnAccount(_ session: TerminalSession, in state: HostViewState) -> Bool {
        session.agentActivity?.name == .claude && session.kind != "iterm2" && !session.isLogin
            && session.job_id == nil && state.canAttach(to: session) && claudeAccounts(in: state).count > 1
    }

    @ViewBuilder private func sessionActions(_ session: TerminalSession, host: TerminalHost, state: HostViewState) -> some View {
        if !session.isLogin {
            if state.sessionRename == nil || (session.job_id == nil && state.sessionClose == nil) {
                Text("Update Agents on this host to manage sessions")
            } else if state.sessionRename == false || (session.job_id == nil && state.sessionClose == false) {
                Text("Some actions require permission from the host")
            }
            Button("Rename Session", systemImage: "pencil") {
                renameTarget = SessionTarget(host: host, session: session)
            }
            .disabled(!canRename(session, in: state))

            if session.offersAgentMode(options: agentOption(for: session, in: state)) {
                Button("Agent Mode & Model…", systemImage: "slider.horizontal.3") {
                    modeRequest = SessionSelection(hostID: host.id, session: session)
                    select(session, on: host, requestInput: true)
                }
                .disabled(!state.canAttach(to: session) || !state.canOpen(session))
            }

            if CrewRole.tools.contains(session.agent_name ?? ""), !session.isNativeITerm, session.job_id == nil {
                let agent = CrewAgent(host: host, session: session)
                TerminalCrewMenu(agent: agent, boards: CrewPlanner.groups(crewAgents).map(\.board),
                                 apply: { role, board in
                    Task {
                        do { try await changeCrew(agent, role: role, board: board) } catch {
                            problem = error.localizedDescription
                        }
                    }
                }, newCrew: { showingCrews = true })
                Button("Show Crews…", systemImage: "person.3") { showingCrews = true }
            }

            if session.offersAccountSwitch(hostSupports: state.accountSwitch == true, reachable: state.canAttach(to: session)) {
                TerminalSwitchAccountMenu(session: session, accounts: usage.reports[host.id] ?? [],
                                          switching: switchingAccounts.contains(SessionSelection(hostID: host.id, session: session))) { account in
                    switchAccount(session, on: host, to: account)
                } cancelQueued: {
                    cancelQueuedSwitch(session, on: host)
                }
            }

            if session.offersMove(options: agentOption(for: session, in: state)) {
                let targets = moveTargets(for: session, from: host)
                Menu("Move to Another Host", systemImage: "arrow.right.circle") {
                    ForEach(targets) { item in
                        Button(item.reason.map { "\(item.host.name) — \($0)" } ?? "Move to \(item.host.name)…") {
                            movePreferred = item.host.id
                            moveTarget = SessionTarget(host: host, session: session)
                        }
                        .disabled(item.reason != nil)
                    }
                    if targets.isEmpty { Text("No other host is paired") }
                }
                .disabled(!canMove(session, from: host, in: state) || session.moveBlocker != nil)
            }

            if session.job_id == nil {
                Button("Close Session", systemImage: "xmark.circle", role: .destructive) {
                    closeTarget = SessionTarget(host: host, session: session)
                }
                .disabled(state.sessionClose != true || !state.canAttach(to: session))
            }
        }
        if selection == SessionSelection(hostID: host.id, session: session) {
            Button("Detach", systemImage: "rectangle.portrait.and.arrow.right", action: detachSelection)
        }
    }

    private func closeSession(_ target: SessionTarget) async {
        do {
            try await TerminalHTTP.closeSession(target.session, on: target.host)
            updateSharedSidebar(on: target.host.id) { $0.forget(target.session, on: target.host.id) }
            inventoryRevision[target.host.id, default: 0] += 1
            states[target.host.id]?.sessions.removeAll { $0.stableIdentity == target.session.stableIdentity }
            if selection == SessionSelection(hostID: target.host.id, session: target.session) { detachSelection() }
            saveInventory()
            await refresh([target.host])
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A host problem in the sidebar says what is wrong and offers what can be done about it, with the same card the pane uses.
    @ViewBuilder private func hostProblemCard(for host: TerminalHost, issue: String, state: HostViewState) -> some View {
        let refused = issue.contains("rejected") || issue.contains("Keychain")
        let seen = state.lastSeen.map { " Last seen \($0.formatted(.relative(presentation: .named)))." } ?? ""
        let problem = TerminalProblem(
            cause: refused ? .notAllowed : .unreachable,
            title: refused ? "\(host.name) needs this device paired again" : "Can’t reach \(host.name)",
            detail: issue + seen,
            raw: "Host: \(host.name)\nAddress: \(host.url.absoluteString)\nError: \(issue)")
        if let phase = wakingHosts[host.id] {
            ProgressView(phase.rawValue).controlSize(.small)
        } else {
            TerminalProblemCard(problem: problem,
                                actions: TerminalProblemCard.actions(for: problem, canWake: host.wakeRelayURL != nil && !host.isLocal)) { action in
                switch action {
                case .tryAgain: Task { await retryConnection(to: host) }
                case .wake: Task { await wake(host) }
                case .hostSettings: if host.isLocal { showingStats = host } else { editingWakeRelay = host }
                case .pairAgain: adding = true
                default: break
                }
            }
            .disabled(retryingHosts.contains(host.id))
        }
    }

    private func availabilityRow(_ issue: String, lastSeen: Date?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(issue).foregroundStyle(.secondary)
            if let lastSeen {
                Text("Last seen \(lastSeen.formatted(.relative(presentation: .named)))")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    #if os(macOS)
    private func recoverKeychainAccess(on host: TerminalHost) async {
        do {
            try await Task.detached(priority: .userInitiated) {
                _ = try HostCredential.load(host.id, allowInteraction: true)
            }.value
            await refresh([host])
        } catch {
            problem = error.localizedDescription
        }
    }
    #endif

    /// What a problem card asks of the workspace.
    private func handleProblemAction(_ action: TerminalProblemAction, on host: TerminalHost, session: TerminalSession,
                                     state: HostViewState) {
        let destination = state.projects.map { [SessionDestination(host: host, projects: $0)] }
        switch action {
        case .wake: Task { await wake(host) }
        case .hostSettings:
            if !host.isLocal { editingWakeRelay = host }
            else if canEditAppearance(host) { editingAppearance = host }
            else { showingStats = host }
        case .restore:
            if let destination, let source = state.recoverable?.first(where: { $0.name == session.name }) {
                starting = NewSessionDestinations(choices: destination, recovery: source)
            }
        case .startNew:
            if let destination { starting = NewSessionDestinations(choices: destination, preferredHost: host.id) }
        case .pairAgain: adding = true
        case .tryAgain, .keepTrying, .openReadOnly, .close: break
        }
    }

    private func retryConnection(to host: TerminalHost) async {
        guard wakingHosts[host.id] == nil, retryingHosts.insert(host.id).inserted else { return }
        wakeProblems[host.id] = nil
        defer { retryingHosts.remove(host.id) }

        await refresh([host], manual: true)
        guard !Task.isCancelled, savedHosts.contains(where: { $0.id == host.id && $0.url == host.url }) else { return }
        #if os(macOS)
        // The helper and tmux servers are separate processes. Retry the loopback
        // connection first so a transient timeout doesn't interrupt other clients.
        if MacServerMode.manages(host), states[host.id]?.problem != nil {
            await serverMode.restore()
            await refresh([host], manual: true)
        }
        #endif
        if states[host.id]?.lastSeen != nil, states[host.id]?.problem == nil {
            connectionRetries[host.id, default: 0] += 1
        }
    }

    private func wake(_ host: TerminalHost) async {
        guard !host.isLocal, let endpoint = host.wakeRelayURL, wakingHosts[host.id] == nil,
              !retryingHosts.contains(host.id) else { return }
        wakingHosts[host.id] = .requesting
        wakeProblems[host.id] = nil
        defer { wakingHosts[host.id] = nil }
        do {
            try await TerminalWakeRelay.send(to: endpoint)
            wakingHosts[host.id] = .connecting
            let deadline = ContinuousClock.now + .seconds(45)
            while ContinuousClock.now < deadline, savedHosts.contains(where: { $0.id == host.id }) {
                await refresh([host])
                if states[host.id]?.problem == nil { return }
                try await Task.sleep(for: .seconds(3))
            }
            if savedHosts.contains(where: { $0.id == host.id }) {
                wakeProblems[host.id] = "Wake requested. The host hasn’t reconnected."
            }
        } catch {
            if !Task.isCancelled { wakeProblems[host.id] = "Wake request failed. \(error.localizedDescription)" }
        }
    }

    private func refresh(_ hosts: [TerminalHost], manual: Bool = false) async {
        reviews.reload()
        await withTaskGroup(of: (UUID, Int, TerminalInventory?, String?, Bool, Bool).self) { tasks in
            for host in hosts where manual || !retryingHosts.contains(host.id) {
                inventoryRevision[host.id, default: 0] += 1
                let revision = inventoryRevision[host.id, default: 0]
                #if os(macOS)
                if MacServerMode.manages(host) {
                    guard let profile = serverMode.profile, serverMode.problem == nil else {
                        states[host.id, default: HostViewState()].problem =
                            serverMode.problem ?? (serverMode.available ? "Starting local Agents service…" : "The local Agents service is missing.")
                        states[host.id]?.needsKeychainAccess = false
                        continue
                    }
                    HostCredential.registerManaged(profile.token, for: host.id)
                }
                #endif
                tasks.addTask {
                    do { return (host.id, revision, try await TerminalHTTP.inventory(on: host, freshConnection: manual), nil, false, false) }
                    catch TerminalHostError.credentials(let status) {
                        return (host.id, revision, nil, TerminalHostError.credentials(status).localizedDescription,
                                status == errSecInteractionNotAllowed || status == errSecAuthFailed, true)
                    }
                    catch TerminalHostError.untrustedCertificate {
                        return (host.id, revision, nil, TerminalHostError.untrustedCertificate.localizedDescription, false, true)
                    }
                    catch TerminalHostError.http(let code) where code == 401 || code == 403 {
                        return (host.id, revision, nil, TerminalHostError.http(code).localizedDescription, false, true)
                    }
                    catch { return (host.id, revision, nil, error.localizedDescription, false, false) }
                }
            }
            for await (id, revision, inventory, error, needsKeychainAccess, definitive) in tasks {
                guard !Task.isCancelled else { return }
                guard inventoryRevision[id, default: 0] == revision else { continue }
                if let inventory {
                    TerminalHangContext.run("apply inventory") { applyInventory(inventory, hostID: id) }
                    #if os(macOS)
                    if sessionLinkRequest == nil, let host = hosts.first(where: { $0.id == id }) {
                        openInitialSession(on: host, inventory: inventory)
                    }
                    #endif
                } else {
                    refreshFailed(hostID: id, error: error, needsKeychainAccess: needsKeychainAccess, definitive: definitive)
                }
            }
        }
        #if os(macOS)
        openNotificationTarget()
        #endif
        await answerNotificationRequest()
        answerLimitRequest()
        TerminalHangContext.run("save inventory") { saveInventory() }
        let live = Set(inboxSources.flatMap { source in source.sessions.map { TerminalInboxModel.liveKey(hostID: source.host.id, session: $0) } })
        inbox.track(inboxItems, live: live)
    }

    /// A refresh failed. Keep the last good inventory (marked as updating) until the host has failed for long enough to
    /// count as offline; an answer that retrying cannot change (credentials, certificate, a refused token) shows at once.
    private func refreshFailed(hostID id: UUID, error: String?, needsKeychainAccess: Bool, definitive: Bool) {
        let now = Date.now
        let health = healthBook.failed(id, at: now)
        let hasInventory = states[id]?.lastSeen != nil
        guard definitive || !hasInventory || health.isOffline(at: now) else {
            if states[id]?.stale != true { states[id]?.stale = true }
            return
        }
        var state = states[id, default: HostViewState()]
        state.problem = error
        state.needsKeychainAccess = needsKeychainAccess
        state.stale = nil
        if let seen = healthBook.lastSeen[id] { state.lastSeen = seen }
        if state != states[id] { states[id] = state }
    }

    private func applyInventory(_ inventory: TerminalInventory, hostID id: UUID) {
        let previous = states[id]
        if let host = hosts.first(where: { $0.id == id }) {
            // Only a previous successful refresh counts: cached or offline sessions carry no live status.
            let live = previous.flatMap { $0.problem == nil ? $0 : nil }
            TerminalNotifications.shared.inventoryChanged(
                on: host,
                previous: (live?.sessions ?? []).filter { live?.socketErrors[$0.socket] == nil },
                current: inventory.sessions, selected: selection,
                isPutAway: { [inbox] key in inbox.isHidden(hostID: host.id, key: key) })
        }
        let retained = (previous?.sessions ?? []).filter { inventory.errors[$0.socket] != nil }
        let timestamp = Date.now
        // Load and memory move every poll; redrawing the sidebar for them every eight seconds is not worth it.
        if let stats = inventory.device_stats, healthBook.shouldPublishStats(stats.load_one_minute, for: id, current: deviceStats[id], new: stats, at: timestamp) {
            deviceStats[id] = stats
        }
        let responding = Set(inventory.online_sources ?? inventory.sessions.map(\.socket))
        let known = responding.union(inventory.errors.keys)
        healthBook.succeeded(id, sources: responding, at: timestamp)
        // The timestamps of this poll live in the health book, not in the state: a poll that found nothing new must
        // not change the state, or every view that reads it is redrawn every eight seconds.
        let sourceLastSeen = (healthBook.sourceSeen[id] ?? [:]).filter { known.contains($0.key) }
        let next = HostViewState(sessions: inventory.sessions + retained,
                                   socketErrors: inventory.errors,
                                   lastSeen: timestamp, projects: inventory.projects,
                                   recoverable: inventory.recoverable, sourceLastSeen: sourceLastSeen,
                                   reportedName: inventory.host_name ?? previous?.reportedName,
                                   loginTools: inventory.login_tools, folderBrowser: inventory.folder_browser,
                                   recentFolders: inventory.recent_folders, agents: inventory.agent_info == nil ? inventory.agents : inventory.agentOptions,
                                   agentInstructions: inventory.agent_instructions, maySetupAgents: inventory.may_setup_agents,
                                   imageUploads: inventory.image_uploads, sessionRename: inventory.session_rename,
                                   sessionClose: inventory.session_close, sharedAppearance: inventory.appearance,
                                   mayEditAppearance: inventory.may_edit_appearance,
                                   autoRestore: inventory.auto_restore,
                                   accountFallbacks: inventory.account_fallbacks,
                                   mayEditHostSettings: inventory.may_edit_host_settings,
                                   unattendedRestart: inventory.unattended_restart,
                                   worktreeRoot: inventory.worktree_root,
                                   worktreeRootCustom: inventory.worktree_root_custom,
                                   worktreeRootDefault: inventory.worktree_root_default,
                                   gitSessions: inventory.git_sessions,
                                   sessionMove: inventory.session_move,
                                   accountSwitch: inventory.account_switch,
                                   sidebarShared: inventory.sidebar == nil ? nil : true,
                                   sidebarMayEdit: inventory.sidebar?.may_edit,
                                   inboxShared: inventory.inbox == nil ? nil : true,
                                   inboxMayEdit: inventory.inbox?.may_edit)
        var comparable = next
        comparable.lastSeen = previous?.lastSeen
        comparable.sourceLastSeen = previous?.sourceLastSeen
        if comparable != previous { states[id] = next }
        if let remote = inventory.inbox, let host = hosts.first(where: { $0.id == id }) { inbox.receive(remote, from: host) }
        if let remote = inventory.sidebar { receiveSidebar(remote, hostID: id) }
        #if os(macOS)
        moveLocalFavorites(inventory.sessions, hostID: id)
        #endif
        followSelectionToSuccessor(in: inventory.sessions, hostID: id)
    }

    /// When the selected session is gone but another one of its restore chain is live, show that one: the old attachment
    /// is dead and the pane would otherwise sit on a frozen screen, or on nothing.
    private func followSelectionToSuccessor(in sessions: [TerminalSession], hostID id: UUID) {
        guard let current = selection, current.hostID == id,
              let host = hosts.first(where: { $0.id == id }) else { return }
        if let live = sessions.first(where: { SessionSelection(hostID: id, session: $0) == current }) {
            selectionLineage = live.lineage
            return
        }
        guard let lineage = selectionLineage,
              let next = sessions.first(where: { $0.socket == current.socket && $0.lineage == lineage }) else { return }
        select(next, on: host, requestInput: true)
    }

    /// The selected session ended because it continues as a new one. The host starts that one a moment later, so ask
    /// until the inventory shows it (the selection then moves by itself, see `followSelectionToSuccessor`).
    private func followReplacement(on host: TerminalHost) {
        guard !followingReplacement, let started = selection else { return }
        followingReplacement = true
        Task { @MainActor in
            defer { followingReplacement = false }
            for _ in 0..<30 {
                await refresh([host], manual: true)
                guard selection == started else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func canEditAppearance(_ host: TerminalHost) -> Bool {
        states[host.id]?.problem == nil && states[host.id]?.mayEditAppearance == true
    }

    private func showHostAppearanceAfterStats(_ host: TerminalHost) {
        appearanceAfterStats = host
        showingStats = nil
    }

    private func openExistingSession(_ host: TerminalHost, _ session: TerminalSession) {
        if var state = states[host.id], !state.sessions.contains(where: { $0.stableIdentity == session.stableIdentity }) {
            state.sessions.append(session)
            states[host.id] = state
        }
        select(session, on: host)
    }

    private func didCreate(_ host: TerminalHost, _ session: TerminalSession) {
        inventoryRevision[host.id, default: 0] += 1
        var state = states[host.id, default: HostViewState()]
        state.sessions.removeAll { $0.stableIdentity == session.stableIdentity }
        state.sessions.insert(session, at: 0)
        state.problem = nil
        state.socketErrors[session.socket] = nil
        state.lastSeen = .now
        var sourceLastSeen = state.sourceLastSeen ?? [:]
        sourceLastSeen[session.socket] = state.lastSeen
        state.sourceLastSeen = sourceLastSeen
        states[host.id] = state
        select(session, on: host, requestInput: true)
        saveInventory()
    }

    #if os(macOS)
    private func openInitialSession(on host: TerminalHost, inventory: TerminalInventory) {
        guard !selectedInitialSession, selection == nil else { return }
        if reopenLastSession,
           let previous = try? JSONDecoder().decode(LastOpenedTerminalSession.self, from: lastOpenedSession),
           hosts.contains(where: { $0.id == previous.selection.hostID }) {
            guard host.id == previous.selection.hostID else { return }
            if let live = inventory.sessions.first(where: { SessionSelection(hostID: host.id, session: $0) == previous.selection }) {
                select(live, on: host)
                return
            }
            if inventory.errors[previous.selection.socket] != nil { return }
            if MacServerMode.manages(host), let managedID = previous.managedID,
               let source = inventory.recoverable?.first(where: { $0.id == managedID && $0.interrupted_by_reboot == true }) {
                selectedInitialSession = true
                Task { await restoreLastSession(source, on: host) }
                return
            }
            lastOpenedSession = Data()
        }
        if let local = hosts.first(where: MacServerMode.manages), let state = states[local.id],
           let first = state.sessions.first(where: state.canAttach) {
            select(first, on: local)
        }
    }

    private func restoreLastSession(_ source: RecoverableTerminalSession, on host: TerminalHost) async {
        do {
            var request = try TerminalHTTP.request(host.endpoint("sessions"), hostID: host.id)
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(NewSessionRequest(
                project: source.project, title: source.name, replaces: source.id
            ))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let result: NewSessionResult = try await TerminalHTTP.fetch(request, on: host)
            guard let restored = result.session else {
                throw TerminalHostError.detail(result.message ?? "Could not restore the last session.")
            }
            if selection == nil {
                states[host.id]?.recoverable?.removeAll { $0.id == source.id }
                didCreate(host, restored)
            }
        } catch {
            problem = error.localizedDescription
        }
    }
    #endif

    private func select(_ session: TerminalSession, on host: TerminalHost, requestInput: Bool = false) {
        #if os(macOS)
        selectedInitialSession = true
        #endif
        collapsed.remove(host.id)
        if let projectID = session.projectID {
            collapsedProjects.remove(ProjectGroup(hostID: host.id, projectID: projectID))
        }
        let target = SessionSelection(hostID: host.id, session: session)
        TerminalOpenTrace.begin("\(host.name)/\(session.name)")
        inboxOpen = false
        #if os(macOS)
        if !session.isLogin, session.job_id == nil {
            let managedID = session.backend_name.flatMap { name in
                name.hasPrefix("gitkittie-") ? String(name.dropFirst("gitkittie-".count)) : nil
            }
            if let data = try? JSONEncoder().encode(LastOpenedTerminalSession(selection: target, managedID: managedID)) {
                lastOpenedSession = data
            }
        }
        #endif
        requestedInput = requestInput ? target : nil
        selectionLineage = session.lineage
        selection = target
        preferredCompactColumn = .detail
    }

    private func detachSelection() {
        #if os(macOS)
        if let previous = try? JSONDecoder().decode(LastOpenedTerminalSession.self, from: lastOpenedSession),
           previous.selection == selection {
            lastOpenedSession = Data()
        }
        #endif
        selection = nil
        preferredCompactColumn = .sidebar
    }

    /// Show the last known inventory at once, marked as updating (never as offline): the host is probably fine and
    /// answers within a second, and its sessions are what the person came for.
    private func restoreInventory() async {
        UserDefaults.standard.removeObject(forKey: "terminal.inventory")
        guard let previous = await Task.detached(priority: .userInitiated, operation: { TerminalInventoryCache.load() }).value else { return }
        for host in hosts where states[host.id] == nil {
            guard var state = previous[host.id] else { continue }
            state.problem = nil
            state.stale = true
            states[host.id] = state
        }
    }

    private func saveInventory() {
        TerminalInventoryCache.save(states.filter { $0.value.lastSeen != nil && $0.value.problem == nil })
        #if os(iOS)
        let available = hosts.flatMap { host -> [TerminalScreenshotTarget] in
            guard let state = states[host.id], state.imageUploads == true else { return [] }
            return orderedSessions(on: host, state: state).compactMap { session in
                guard state.canAttach(to: session), !session.isLogin, session.job_id == nil else { return nil }
                return TerminalScreenshotTarget(hostID: host.id, session: session.stableIdentity,
                                                hostName: host.name, sessionName: session.name)
            }
        }
        guard healthBook.publishedScreenshotTargets != available else { return }
        do {
            try TerminalScreenshotInbox.publish(available)
            healthBook.publishedScreenshotTargets = available
        }
        catch {
            // The share target shows the storage error in its own UI.
        }
        #endif
    }

    private func add(_ host: TerminalHost, token: String) throws {
        let next = try JSONEncoder().encode(savedHosts + [host])
        try HostCredential.save(token, for: host.id)
        stored = next
    }

    #if os(macOS)
    private func registerLocalServer(_ profile: MacServerProfile) {
        if let existing = hosts.first(where: { $0.url.absoluteString == profile.address }) {
            HostCredential.registerManaged(profile.token, for: existing.id)
            Task { await refresh([existing]) }
            return
        }
        do {
            let host = try TerminalHost(name: profile.name, address: profile.address)
            let next = try JSONEncoder().encode(savedHosts + [host])
            HostCredential.registerManaged(profile.token, for: host.id)
            stored = next
        } catch { problem = error.localizedDescription }
    }
    #endif

    private func remove(_ host: TerminalHost) {
        do {
            let next = try JSONEncoder().encode(savedHosts.filter { $0.id != host.id })
            try HostCredential.remove(host.id)
            if selection?.hostID == host.id { detachSelection() }
            collapsedProjects = collapsedProjects.filter { $0.hostID != host.id }
            inventoryRevision[host.id, default: 0] += 1
            states[host.id] = nil
            deviceStats[host.id] = nil
            connectionRetries[host.id] = nil
            updateSidebarOrder { $0.removeDevice(host.id) }
            saveInventory()
            stored = next
        } catch { problem = error.localizedDescription }
    }
}

private struct RenameTerminalSession: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let session: TerminalSession
    let saved: (TerminalSession) -> Void
    @State private var name: String
    @State private var working = false
    @State private var issue: String?
    @FocusState private var focused: Bool

    init(host: TerminalHost, session: TerminalSession, saved: @escaping (TerminalSession) -> Void) {
        self.host = host
        self.session = session
        self.saved = saved
        _name = State(initialValue: session.name)
    }

    var body: some View {
        TerminalSheet(title: "Rename Session") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Session name").font(.subheadline.weight(.semibold))
                TextField("Session name", text: $name)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .focused($focused)
                    .onSubmit(save)
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } secondary: {
            Button("Cancel") { dismiss() }.disabled(working)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
        } primary: {
            Button("Save", action: save)
                .disabled(working || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #if os(macOS)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                #endif
        }
        #if os(macOS)
        .frame(width: 420, height: issue == nil ? 194 : 225)
        #endif
        .interactiveDismissDisabled(working)
        .onAppear { focused = true }
    }

    private func save() {
        guard !working, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        working = true
        issue = nil
        Task {
            defer { working = false }
            do {
                saved(try await TerminalHTTP.renameSession(session, on: host, name: name))
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}

private struct AddTerminalHost: View {
    @Environment(\.dismiss) private var dismiss
    @State private var discovery = TerminalDiscovery()
    @State private var nearby: NearbyTerminalHost?
    @State private var usesInvite = false
    @State private var manual = false
    @State private var invite = ""
    @State private var pairing = false
    @State private var name = ""
    @State private var address = ""
    @State private var token = ""
    @State private var problem: String?
    @State private var approvalAttempt: UUID?
    @State private var pendingApproval: TerminalHTTP.PairingRequest?
    @State private var discoveryTimedOut = false
    #if os(iOS)
    @State private var scanning = false
    #endif
    let save: (TerminalHost, String) throws -> Void

    private var title: String { manual ? "Add by Address" : usesInvite || nearby != nil ? "Pair a Host" : "Add Host" }

    @ViewBuilder private var primaryAction: some View {
        if usesInvite {
            Button("Pair") { pair(with: nearby) }
                .disabled(invite.isEmpty || pairing)
        } else if manual {
            Button("Add") {
                do {
                    try save(TerminalHost(name: name, address: address), token.trimmingCharacters(in: .whitespacesAndNewlines))
                    token = ""
                    dismiss()
                } catch { problem = error.localizedDescription }
            }
            .disabled(name.isEmpty || address.isEmpty || token.isEmpty)
        }
    }

    private var panelContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if usesInvite || manual || nearby != nil {
                    Button("Nearby Hosts", systemImage: "chevron.left", action: showNearbyHosts)
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .disabled(pairing)
                }
                if manual {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Name", text: $name)
                        TextField("HTTPS address", text: $address)
                        SecureField("Device token", text: $token)
                            #if os(iOS)
                            .textContentType(.oneTimeCode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                    }
                    .textFieldStyle(.roundedBorder)
                } else if usesInvite {
                    invitePanel
                } else if let nearby {
                    approvalPanel(for: nearby)
                } else {
                    nearbyPanel
                }
                if pairing { ProgressView("Pairing…").controlSize(.small) }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity)
        }
        .background(pairingBackground)
    }

    var body: some View {
        #if os(macOS)
        let panel = TerminalPanel(title: title) {
            panelContent
        } actions: {
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            primaryAction.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        #else
        let panel = NavigationStack {
            panelContent.mobileTerminalForm().navigationTitle(title).toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { primaryAction }
            }
        }
        #endif
        panel
        .onAppear { discovery.start() }
        .onDisappear {
            discovery.stop()
            cancelApproval()
        }
        .task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            discoveryTimedOut = true
        }
        .task(id: approvalAttempt) {
            guard let attempt = approvalAttempt, let nearby else { return }
            await requestApproval(from: nearby, attempt: attempt)
        }
        #if os(macOS)
        .frame(width: 460, height: manual || usesInvite || nearby != nil ? 390 : 480)
        #else
        .tint(MobileTerminalTheme.accent)
        .fullScreenCover(isPresented: $scanning) {
            NavigationStack {
                TerminalInviteScanner { payload in
                    scanning = false
                    invite = payload
                    pair(with: nearby)
                } didFail: {
                    scanning = false
                    problem = "The camera is unavailable. You can paste the pairing invite."
                }
                .navigationTitle("Scan Pairing Code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { scanning = false } }
                }
            }
        }
        #endif
    }

    private var pairingBackground: Color {
        #if os(macOS)
        TerminalChrome.background
        #else
        MobileTerminalTheme.background
        #endif
    }

    private var pairingSurface: Color {
        #if os(macOS)
        TerminalChrome.chrome
        #else
        MobileTerminalTheme.surface
        #endif
    }

    private var nearbyPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Nearby Hosts").font(.headline)
            if let issue = discovery.problem {
                Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.secondary)
            } else if discovery.hosts.isEmpty {
                if discoveryTimedOut {
                    Text("No nearby hosts. Turn on Server Mode on the Mac you want to pair.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ProgressView("Looking for nearby hosts…").controlSize(.small)
                }
            } else {
                VStack(spacing: 1) {
                    ForEach(discovery.hosts) { host in
                        Button {
                            nearby = host
                            usesInvite = host.pairingFingerprint == nil
                            problem = nil
                        } label: {
                            HStack(spacing: 11) {
                                Image(systemName: "desktopcomputer").foregroundStyle(.tint)
                                Text(host.name).lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(pairingSurface, in: RoundedRectangle(cornerRadius: 12))
            }
            Divider().padding(.vertical, 4)
            Text("Remote Hosts").font(.headline)
            Text("Use an invite or private HTTPS address for a VPS or a host on another network.")
                .font(.callout).foregroundStyle(.secondary)
            #if os(iOS)
            scanButton
            #endif
            Button("Use a Pairing Invite", systemImage: "doc.on.clipboard") {
                usesInvite = true
                problem = nil
            }
            Button("Add by Address", systemImage: "link") {
                manual = true
                problem = nil
            }
            .font(.callout)
        }
        .buttonStyle(.borderless)
    }

    private func approvalPanel(for host: NearbyTerminalHost) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(host.name, systemImage: "desktopcomputer")
                .font(.title3.weight(.semibold))
            if let pendingApproval {
                ProgressView("Waiting for approval…")
                    .controlSize(.small)
                Text("On the host, match this ID and tap Accept.")
                    .font(.callout).foregroundStyle(.secondary)
                Text(pendingApproval.verification).font(.body.monospaced().weight(.semibold))
                Button("Cancel Request", action: cancelApproval)
            } else {
                Button(approvalAttempt == nil ? "Request Pairing" : "Sending Request…", systemImage: "link.badge.plus") {
                    problem = nil
                    approvalAttempt = UUID()
                }
                .buttonStyle(.borderedProminent)
                .disabled(approvalAttempt != nil)
                Button("Use a Pairing Invite") {
                    cancelApproval()
                    problem = nil
                    usesInvite = true
                }
                .disabled(approvalAttempt != nil)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(pairingSurface, in: RoundedRectangle(cornerRadius: 12))
    }

    private var invitePanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let nearby {
                Label(nearby.name, systemImage: "desktopcomputer")
                    .font(.title3.weight(.semibold))
            }
            Text("Use the invite from the host you want to pair.")
                .font(.callout)
                .foregroundStyle(.secondary)
            #if os(iOS)
            scanButton
            #endif
            SecureField("Pairing invite", text: $invite)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .textContentType(.oneTimeCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
                .onSubmit { if !invite.isEmpty && !pairing { pair(with: nearby) } }
            PasteButton(payloadType: String.self) { values in
                if let value = values.first { invite = value }
            }
            .disabled(pairing)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(pairingSurface, in: RoundedRectangle(cornerRadius: 12))
    }

    #if os(iOS)
    private var scanButton: some View {
        Button("Scan Pairing Code", systemImage: "qrcode.viewfinder") {
            usesInvite = true
            Task { await openScanner() }
        }
        .disabled(pairing)
        .accessibilityIdentifier("terminal-scan-invite")
    }

    private func openScanner() async {
        problem = nil
        guard DataScannerViewController.isSupported,
              await AVCaptureDevice.requestAccess(for: .video),
              DataScannerViewController.isAvailable else {
            problem = "The camera is unavailable. You can paste the pairing invite."
            return
        }
        scanning = true
    }
    #endif

    private func showNearbyHosts() {
        cancelApproval()
        nearby = nil
        usesInvite = false
        manual = false
        invite = ""
        problem = nil
    }

    private func cancelApproval() {
        let pending = pendingApproval
        approvalAttempt = nil
        pendingApproval = nil
        if let pending {
            Task { _ = try? await TerminalHTTP.pairingStatus(pending, cancel: true) }
        }
    }

    private func requestApproval(from nearby: NearbyTerminalHost, attempt: UUID) async {
        defer {
            if approvalAttempt == attempt {
                pendingApproval = nil
                approvalAttempt = nil
            }
        }

        do {
            let host = try TerminalHost(name: nearby.name, address: nearby.address,
                                        certificateSHA256: nearby.pairingFingerprint)
            #if os(macOS)
            let model = "Mac"
            #else
            let model = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
            #endif
            let pending = try await TerminalHTTP.requestPairing(on: host, device: model)
            guard approvalAttempt == attempt, !Task.isCancelled else {
                Task { _ = try? await TerminalHTTP.pairingStatus(pending, cancel: true) }
                return
            }
            pendingApproval = pending
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2))
                let reply = try await TerminalHTTP.pairingStatus(pending)
                guard approvalAttempt == attempt, !Task.isCancelled else { return }
                switch reply.status {
                case "pending": continue
                case "approved":
                    try save(host, pending.token)
                    pendingApproval = nil
                    dismiss()
                    return
                case "declined":
                    problem = "The host declined the pairing request."
                default:
                    problem = "This pairing request ended. You can send another."
                }
                return
            }
        } catch {
            if approvalAttempt == attempt, !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    private func pair(with nearby: NearbyTerminalHost?) {
        pairing = true
        problem = nil
        Task {
            defer { pairing = false }
            do {
                let invitation = try TerminalPairingInvite(invite)
                let name = invitation.host_name ?? nearby?.name ?? URLComponents(string: invitation.url)?.host ?? ""
                let host = try TerminalHost(name: name, address: invitation.url,
                                            certificateSHA256: invitation.certificate_sha256)
                if let nearby, host.url.absoluteString != nearby.address { throw TerminalHostError.invalidInvite }
                let token = try await TerminalHTTP.redeem(invitation, on: host)
                try save(host, token)
                invite = ""
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}

private struct TerminalSubagentsPanel: View {
    @Environment(\.dismiss) private var dismiss
    let sessionName: String
    let roster: [TerminalSubagent]

    var body: some View {
        TerminalSheet(title: "Subagents") {
            Group {
                if roster.isEmpty {
                    ContentUnavailableView("No Live Subagent Reports", systemImage: "person.2")
                } else {
                    List {
                        Section(sessionName) {
                            ForEach(TerminalSubagentOrder.rows(roster)) { row in
                                LabeledContent {
                                    Label(row.agent.statusLabel, systemImage: row.agent.statusIcon)
                                        .foregroundStyle(.secondary)
                                } label: {
                                    TerminalSubagentText(agent: row.agent)
                                }
                                .padding(.leading, CGFloat(row.depth) * 18)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(row.agent.accessibilitySummary)
                            }
                        }
                    }
                }
            }
        } secondary: {
        } primary: {
            Button("Done") { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 390, minHeight: 280)
        #endif
    }
}

struct TerminalAgentMark: View {
    let name: TerminalAgentName
    let size: CGFloat

    static func symbol(_ name: TerminalAgentName) -> String {
        switch name {
        case .claude: "asterisk"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .gemini: "sparkle"
        case .opencode: "square.dashed"
        case .grok: "bolt.horizontal"
        }
    }

    private var style: (symbol: String, color: Color) { (Self.symbol(name), name.tint) }

    var body: some View {
        Image(systemName: style.symbol)
            .font(.system(size: size * 0.51, weight: .semibold))
            .foregroundStyle(style.color)
            .frame(width: size, height: size)
            .background(style.color.opacity(0.13), in: RoundedRectangle(cornerRadius: size * 0.25))
            .accessibilityHidden(true)
    }
}

private struct TerminalSidebarAgentStatus: View {
    let activity: TerminalAgentActivity
    var selected = false

    private var tint: Color {
        switch activity.state {
        case .running: return selected ? .yellow : .orange
        case .waitingForInput, .needsAttention: return .orange
        case .done: return .green
        case .idle, nil: return selected ? .white.opacity(0.75) : .secondary
        }
    }

    private var text: String {
        [activity.name?.label, activity.state?.label ?? "Status not reported"]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        #if os(macOS)
        Group {
            if let state = activity.state {
                ViewThatFits(in: .horizontal) {
                    statusBadge(state).fixedSize(horizontal: true, vertical: false)
                    statusMark
                }
            } else {
                statusMark
            }
        }
        .help(text)
        .accessibilityHidden(true)
        #else
        HStack(spacing: 6) {
            if let name = activity.name {
                Text(name.label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let state = activity.state { statusBadge(state) }
        }
        .accessibilityLabel(text)
        #endif
    }

    private func statusBadge(_ state: TerminalAgentState) -> some View {
        HStack(spacing: 4) {
            statusMark
            Text(state.label).lineLimit(1)
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(selected ? 0.20 : 0.13), in: Capsule())
    }

    private var statusMark: some View {
        Image(systemName: activity.state?.icon ?? "circle")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(tint)
            .accessibilityHidden(true)
    }
}

private struct TerminalAgentBadge: View {
    let activity: TerminalAgentActivity
    var selected = false
    var showSubagents = true

    private var tone: Color {
        if selected { return .white }
        switch activity.state {
        case .running: return .orange
        case .waitingForInput, .needsAttention: return .orange
        case .done: return .green
        case .idle, nil: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(activity.label, systemImage: activity.state?.icon ?? "sparkles")
                .foregroundStyle(tone)
            if showSubagents, let summary = activity.subagentsLabel {
                Text(summary)
                    .foregroundStyle(selected ? Color.white.opacity(0.9) : Color.secondary)
            }
        }
        .font(.caption2)
        .accessibilityElement(children: .combine)
    }
}

#if os(iOS)
private extension EnvironmentValues {
    @Entry var terminalDraft: Binding<String> = .constant("")
}
#endif

#if os(macOS)
private extension ToolbarContent {
    @ToolbarContentBuilder func terminalToolbarAppearance() -> some ToolbarContent {
        if #available(macOS 26, *) { sharedBackgroundVisibility(.hidden) }
        else { self }
    }
}
#endif

private struct SessionPane: View {
    let host: TerminalHost
    let terminal: TerminalSession
    let projectName: String?
    let reachable: Bool
    let availabilityIssue: String?
    let imageUploads: Bool
    let lastConfirmedAt: Date?
    let connectionRetry: Int
    let requestInitialInput: Bool
    /// Tells the sidebar whether this pane is still attaching, so the session's row can show it.
    let connecting: (Bool) -> Void
    let resolveParent: (String) -> (name: String, open: () -> Void)?
    let taskLink: URL?
    let detach: () -> Void
    let renameSession: (() -> Void)?
    let agentOptions: TerminalAgentOption?
    /// Gives the sidebar the host's confirmed mode and model after a change.
    let modeChanged: (TerminalSession) -> Void
    let requestModePanel: Bool
    let modePanelShown: () -> Void
    let showRestart: () -> Void
    let continueOnAccount: (() -> Void)?
    /// The person answered the limit banner: the session moved to a fallback account, or "Not Now".
    let limitAnswered: (TerminalLimitAnswer) -> Void
    /// The host ended the attachment because the session continues as a new one (an account switch, here or on another
    /// device): the workspace follows it to the successor.
    let sessionReplaced: () -> Void
    /// The agent's accounts with their usage when this session can be switched to another account (nil when it cannot).
    let accountChoices: [TerminalUsageAccount]?
    let accountSwitching: Bool
    let switchAccount: (String) -> Void
    let cancelAccountSwitch: () -> Void
    /// Opens the Move Session sheet; nil when this session cannot be offered for a move.
    let moveSession: (() -> Void)?
    /// Present for a session in a git repository when this device may use git there.
    let git: SessionGit?
    /// Lets the workspace do what a problem card offers that the pane cannot: wake, host settings, restore, start new, pair.
    let problemAction: (TerminalProblemAction) -> Void
    let canWake: Bool
    /// The menu behind the session's name in the header: the agents worked with most recently, and the full list.
    let switcher: TerminalSwitcher
    @State private var diagnosis: TerminalProblem?
    @State private var showingChanges = false
    @StateObject private var pullRequest = TerminalPullRequestModel()
    @AppStorage(TerminalConnection.takeInputOnTypingKey) private var takeInputOnTyping = false
    @AppStorage(TerminalConnection.takeInputOnFocusKey) private var takeInputOnFocus = true
    @AppStorage(TerminalTextSize.preferenceKey) private var fontSize = TerminalTextSize.standard
    @AppStorage(TerminalCommandFolds.preferenceKey) private var collapseCommands = true
    @State private var commandFolds = TerminalCommandFolds()
    #if os(macOS)
    @AppStorage(TerminalSessionCommands.autoInputKey) private var autoInput = true
    #endif
    @State private var connection = TerminalConnection()
    @State private var attempt = 0
    @State private var recovery = TerminalAttachmentRecovery()
    @State private var reconnectBackoff = TerminalReconnectBackoff()
    /// An attachment ended and the pane is waiting to attach again on its own.
    @State private var reconnecting = false
    @State private var showingHistory = false
    @State private var resumeNotice: String?
    @State private var showingImages = false
    @State private var uploadingImage = false
    @State private var imageProblem: String?
    @State private var showingSubagents = false
    @State private var showingJob = false
    @State private var pendingPaste: String?
    @State private var wantsRestoredInput = false
    #if os(iOS)
    @Environment(\.terminalDraft) private var draft
    @Environment(\.scenePhase) private var scenePhase
    @State private var mobileInput = MobileTerminalInput()
    @State private var showingComposer = false
    @State private var sendingSharedScreenshot = false
    @State private var screenshotIssue: String?
    @State private var screenshotRetry = 0
    @State private var historyDrag: TerminalHistoryDrag?
    #endif
    @State private var showingTextSize = false
    @State private var showingMode = false
    @State private var agentMode = TerminalAgentModeModel()
    @State private var approvalModel = TerminalApprovalModel()
    @State private var questionsModel = TerminalQuestionsModel()
    @State private var limitWorking = false
    @State private var limitIssue: String?
    @State private var dismissedSwitch: TimeInterval?
    @State private var previewTarget: PreviewTarget?
    @State private var linkRequest: URL?
    @State private var removalRequest = false
    @State private var paletteOwner = UUID()
    @Environment(TerminalPaletteRegistry.self) private var palette

    private struct PreviewTarget: Hashable {
        let port: Int
        let path: String
    }

    /// The session came into focus: with Take Input When Focused, this device takes input, also
    /// from another device. Only on these moments, so two open devices never take it back and forth.
    private func focused() {
        guard takeInputOnFocus, !terminal.isLogin, !showsChat, !showsChanges else { return }
        connection.takeControlOnFocus()
    }

    private var canTakeInputOnTyping: Bool {
        takeInputOnTyping && connection.connected && connection.mayControl && !showsChat && !showsChanges
    }

    private var isConnecting: Bool { !connection.connected && connection.problem == nil }

    private var inputStatus: String {
        if !connection.connected {
            return connection.problem != nil || !reachable ? "Disconnected" : "Connecting…"
        }
        return connection.youControl ? "You have input" : (connection.controller.map { "\($0) has input" } ?? "Viewing")
    }

    private var inputCapability: String? {
        guard connection.connected, connection.mayControl, !terminal.isLogin else { return nil }
        if terminal.isNativeITerm { return "Keyboard only · Local input stays active" }
        return terminal.job_id == nil ? "Direct tmux clients can also type" : nil
    }

    private var canFoldCommands: Bool { !terminal.isNativeITerm && !terminal.isLogin }

    private var chatSupported: Bool {
        guard let name = terminal.agentActivity?.name else { return true }
        return (agentOptions?.capabilities ?? name.builtinCapabilities).chat
    }
    private var showsChat: Bool { terminal.conversation == true && chatSupported && TerminalChatChoices.shared.showsChat(terminal) }

    /// The Changes view covers the terminal and the chat while it is open.
    private var showsChanges: Bool { showingChanges && git != nil }

    @ViewBuilder private var changesOverlay: some View {
        if showsChanges, let git {
            TerminalChangesView(host: host, session: terminal, git: git, removalRequest: $removalRequest) {
                showingChanges = false
            }
        }
    }

    /// The branch's pull request, read when the pane opens and when the agent's activity changes.
    @ViewBuilder private var pullRequestChip: some View {
        if git != nil, let status = pullRequest.status {
            TerminalPullRequestChip(status: status)
        } else if git != nil, let problem = pullRequest.problem {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help("Pull request status: \(problem)")
        }
    }

    @ViewBuilder private var changesSwitch: some View {
        if git != nil {
            Toggle(isOn: $showingChanges) {
                Label("Changes", systemImage: "plus.forwardslash.minus")
            }
            .toggleStyle(.button)
            .help("Show the changes, commit, push and open a pull request")
            .accessibilityIdentifier("terminal-changes-switch")
        }
    }

    @ViewBuilder private var chatSwitch: some View {
        if terminal.conversation == true, chatSupported {
            // The system's own segmented control, so it sits level with the other toolbar buttons.
            Picker("Session view", selection: Binding(get: { showsChat },
                                                      set: { TerminalChatChoices.shared.set($0, for: terminal) })) {
                Image(systemName: "terminal").accessibilityLabel("Terminal").tag(false)
                Image(systemName: "bubble.left.and.bubble.right").accessibilityLabel("Chat").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            #if os(macOS)
            .help("Switch between the terminal and the chat view")
            #endif
            .accessibilityIdentifier("terminal-chat-switch")
        }
    }

    private var chatAccess: ChatAccess {
        if connection.youControl { return .input }
        return connection.connected && connection.mayControl ? .takeable : .viewOnly
    }

    /// The agent asks something only the terminal can answer.
    private var chatWaitingForTerminal: Bool {
        #if os(iOS)
        if connection.youControl, mobileInput.choicePrompt != nil { return true }
        #endif
        guard reachable, !terminal.isLogin, let state = terminal.agentActivity?.state else { return false }
        return state == .waitingForInput || state == .needsAttention
    }

    /// The session reports the agent as running, or subagents as working.
    private var chatAgentWorking: Bool {
        guard reachable, !terminal.isLogin, let activity = terminal.agentActivity else { return false }
        return activity.state == .running || (activity.subagentsWorking ?? 0) > 0
    }

    /// The permission request the chat shows above its composer, answered like the terminal's own card.
    private var chatApproval: TerminalApproval? { terminal.approval(reachable: reachable && connection.connected) }

    /// The approval and questions cards, both in a dock that animates them in and out.
    private var chatApprovalCard: AnyView? { AnyView(requestDocks) }

    private var requestDocks: some View {
        Group { requestDockViews }
            .onChange(of: terminal.pending_approval?.id) { _, id in
                approvalModel.error = nil
                approvalModel.noting = false
                approvalModel.note = ""
                if id != nil { approvalModel.outcome = nil }
            }
            .onChange(of: terminal.pending_questions?.id) { _, id in
                questionsModel.error = nil
                if id != nil { questionsModel.outcome = nil }
            }
            .onChange(of: terminal.pending_questions?.current?.id) { _, _ in questionsModel.text = "" }
    }

    @ViewBuilder private var requestDockViews: some View {
        let live = reachable && connection.connected
        TerminalFloatingDock(item: terminal.approval(reachable: live), outcome: approvalModel.outcome) { approval, outcome in
            TerminalApprovalCard(approval: approval, model: approvalModel, unavailable: approvalUnavailable,
                                 outcome: outcome) { choice, note in
                answerApproval(approval, choice: choice, note: note)
            }
        }
        TerminalFloatingDock(item: terminal.questions(reachable: live), outcome: questionsModel.outcome) { asked, outcome in
            TerminalQuestionsCard(questions: asked, model: questionsModel, unavailable: approvalUnavailable,
                                  outcome: outcome) { action in
                answerQuestions(asked, action)
            }
        }
    }

    private var chatCanChangeMode: Bool {
        reachable && connection.connected && terminal.offersAgentMode(options: agentOptions)
    }

    /// Escape: interrupts Claude Code and Codex alike. Takes input first when this device does not hold it.
    private func interruptAgent() async throws {
        let attachment = try await holdInput(retry: "interrupt again")
        attachment.type(Data([0x1b]))
    }

    /// Types a chat message into the session and submits it, taking input first when this device
    /// does not have it. The same delivery as the iOS Compose sheet's "send and submit".
    private func sendChatMessage(_ text: String) async throws {
        let attachment = try await holdInput(retry: "send again")
        #if os(iOS)
        try await sendMobileDraft(text, submit: true)
        #else
        let payload = try TerminalDraftPayload.make(
            text, submit: true, bracketed: !terminal.isNativeITerm && attachment.acceptsBracketedPaste?() == true)
        guard await attachment.sendDraft(payload) else { throw TerminalDraftError.delivery }
        #endif
    }

    /// This device's attachment holding input, taking it first when needed, as typing does.
    private func holdInput(retry: String) async throws -> TerminalConnection {
        let attachment = connection
        if !attachment.youControl {
            guard attachment.connected, attachment.mayControl else {
                throw TerminalHostError.detail("This device can’t type into the session.")
            }
            attachment.takeControl()
            let deadline = Date().addingTimeInterval(5)
            while !attachment.youControl, Date() < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard attachment.youControl, connection === attachment else {
                throw TerminalHostError.detail("Couldn’t take input. Use Take Control, then \(retry).")
            }
        }
        return attachment
    }

    /// Ask the host to change the agent's mode or model. The session shows the host's confirmed state, never a guess.
    private func changeAgentMode(permission: String?, model: String?) {
        guard agentMode.busy == nil else { return }
        agentMode.error = nil
        agentMode.busy = permission ?? model
        let target = terminal
        Task {
            defer { agentMode.busy = nil }
            do {
                _ = try await holdInput(retry: "try again")
                let result = try await TerminalHTTP.changeAgentMode(target, on: host, permission: permission, model: model)
                modeChanged(result.session)
            } catch {
                agentMode.error = error.localizedDescription
            }
        }
    }

    /// Answer the agent's request. The host checks that the same request is still on screen and confirms it has gone;
    /// the card disappears only when the host reports that.
    private func answerApproval(_ approval: TerminalApproval, choice: TerminalApproval.Choice, note: String?) {
        guard approvalModel.busy == nil else { return }
        approvalModel.error = nil
        approvalModel.busy = choice.id
        let target = terminal
        Task {
            defer { approvalModel.busy = nil }
            do {
                _ = try await holdInput(retry: "try again")
                let result = try await TerminalHTTP.answerApproval(target, on: host, approvalID: approval.id,
                                                                   choice: choice.id, note: note)
                approvalModel.outcome = choice.kind == "deny" ? .declined : .approved
                modeChanged(result.session)
                approvalModel.noting = false
                approvalModel.note = ""
            } catch {
                approvalModel.error = error.localizedDescription
            }
        }
    }

    /// Open, answer, skip or put away Codex's questions. The host checks that the same questions are still on Codex's
    /// screen and confirms Codex has moved on; the card changes only when the host reports that.
    private func answerQuestions(_ asked: TerminalQuestions, _ action: TerminalQuestionsCard.Action) {
        guard questionsModel.busy == nil else { return }
        questionsModel.error = nil
        questionsModel.busy = asked.id
        let target = terminal
        Task {
            defer { questionsModel.busy = nil }
            do {
                _ = try await holdInput(retry: "try again")
                let result: TerminalHTTP.QuestionsAnswer
                var done: TerminalDockOutcome?
                switch action {
                case .open:
                    result = try await TerminalHTTP.answerQuestions(target, on: host, pendingID: asked.id, action: "open")
                case .close:
                    result = try await TerminalHTTP.answerQuestions(target, on: host, pendingID: asked.id, action: "close")
                case .skip:
                    result = try await TerminalHTTP.answerQuestions(target, on: host, pendingID: asked.id, action: "skip")
                    done = .skipped
                case .option(let number):
                    result = try await TerminalHTTP.answerQuestions(target, on: host, pendingID: asked.id, action: "answer",
                                                                    choice: number)
                    done = .answered
                case .text(let text):
                    result = try await TerminalHTTP.answerQuestions(target, on: host, pendingID: asked.id, action: "answer",
                                                                    text: text)
                    done = .answered
                }
                // The result shows only when the last question is gone; the next question replaces the card's content.
                questionsModel.outcome = result.session.pending_questions == nil ? done : nil
                questionsModel.text = ""
                modeChanged(result.session)
            } catch {
                questionsModel.error = error.localizedDescription
            }
        }
    }

    /// Switch to the fallback account, or hide the offer until the limit resets. The host re-checks that the agent still
    /// shows the limit and is idle, so a late tap never switches a session that has moved on.
    private func answerLimit(switchNow: Bool) {
        guard !limitWorking else { return }
        limitWorking = true
        limitIssue = nil
        let target = terminal
        Task {
            defer { limitWorking = false }
            do {
                limitAnswered(try await TerminalHTTP.answerLimitSwitch(target, on: host, switchNow: switchNow))
            } catch {
                limitIssue = error.localizedDescription
            }
        }
    }

    private var approvalUnavailable: String? {
        if !reachable || !connection.connected { return "Connect to the session to answer." }
        if !connection.mayControl { return "This device may not type in this session, so it cannot answer." }
        return nil
    }

    private var modeUnavailable: String? {
        if !reachable || !connection.connected { return "Connect to the session to change its mode." }
        if !connection.mayControl { return "This device may not type in this session, so it cannot change the mode." }
        return nil
    }

    private var previews: [TerminalPreview] { reachable ? terminal.previews ?? [] : [] }

    private func openPreview(_ preview: TerminalPreview, path: String? = nil) {
        previewTarget = PreviewTarget(port: preview.port, path: path ?? preview.startPath)
    }

    /// A clicked localhost link: a preview when the host found that server, otherwise the system's own handling.
    private func openLocalLink(_ url: URL) {
        let port = url.port ?? (url.scheme == "https" ? 443 : 80)
        if let preview = previews.first(where: { $0.port == port }) {
            let path = url.path(percentEncoded: true)
            openPreview(preview, path: (path.isEmpty ? "/" : path) + (url.query(percentEncoded: true).map { "?\($0)" } ?? ""))
            return
        }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// Open Preview: one button for one server, a menu for several. A capsule in the Mac status bar, an icon on iOS.
    @ViewBuilder private func previewControl(compact: Bool) -> some View {
        if !previews.isEmpty {
            if previews.count == 1, let only = previews.first {
                Button { openPreview(only) } label: { previewLabel(only.label, compact: compact) }
                    .buttonStyle(.plain)
                    .help("Open Preview of \(only.label)")
                    .accessibilityLabel("Open Preview of \(only.label)")
                    .accessibilityIdentifier("terminal-open-preview")
            } else {
                Menu {
                    ForEach(previews) { preview in
                        Button(preview.label + (preview.title.map { " · \($0)" } ?? "")) { openPreview(preview) }
                    }
                } label: { previewLabel("\(previews.count) previews", compact: compact) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .help("Open Preview")
                    .accessibilityLabel("Open Preview")
                    .accessibilityIdentifier("terminal-open-preview")
            }
        }
    }

    @ViewBuilder private func previewLabel(_ text: String, compact: Bool) -> some View {
        if compact {
            Image(systemName: "globe")
        } else {
            Label(text, systemImage: "globe")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.15), in: Capsule())
                .foregroundStyle(Color.accentColor)
        }
    }

    @ViewBuilder private var previewInspector: some View {
        if let target = previewTarget {
            TerminalPreviewPane(host: host, session: terminal,
                                preview: previews.first(where: { $0.port == target.port })
                                    ?? TerminalPreview(port: target.port, scheme: nil, url_hint: nil, title: nil, exposed: nil, seen: nil),
                                path: target.path) { previewTarget = nil }
                .id(target)
                .inspectorColumnWidth(min: 320, ideal: 560, max: 1400)
        }
    }

    @ViewBuilder private var modeChip: some View {
        TerminalAgentModeChip(session: terminal, busy: agentMode.busy != nil) { showingMode = true }
    }

    var body: some View {
        sessionContent
            .inspector(isPresented: Binding(get: { previewTarget != nil }, set: { if !$0 { previewTarget = nil } })) {
                previewInspector
            }
            .onChange(of: linkRequest) { _, url in
                guard let url else { return }
                linkRequest = nil
                openLocalLink(url)
            }
            .onChange(of: paletteSignature, initial: true) { _, _ in
                palette.setSessionCommands(paletteCommands, owner: paletteOwner)
            }
            .onChange(of: showingChanges) { _, shown in
                if !shown { removalRequest = false }
            }
            .task(id: git != nil ? terminal.id : nil) {
                guard git != nil else { return }
                await pullRequest.refresh(host: host, session: terminal)
            }
            .onChange(of: terminal.agentActivity?.state?.label) { _, _ in
                guard git != nil else { return }
                Task { await pullRequest.refresh(host: host, session: terminal) }
            }
            .onDisappear { palette.clearSessionCommands(owner: paletteOwner) }
    }

    /// What the palette's commands for this session were built from. They are rebuilt when it changes; availability that
    /// depends on the live connection is read when the palette lists them.
    private struct PaletteSignature: Hashable {
        let terminal: TerminalSession
        let reachable: Bool
        let showsChat: Bool
        let showsChanges: Bool
        let hasGit: Bool
        let canRemoveWorktree: Bool
        let options: TerminalAgentOption?
    }

    private var paletteSignature: PaletteSignature {
        PaletteSignature(terminal: terminal, reachable: reachable, showsChat: showsChat, showsChanges: showingChanges,
                         hasGit: git != nil, canRemoveWorktree: git?.canRemoveWorktree == true, options: agentOptions)
    }

    /// The commands only this pane can run, for the palette: the same actions as its toolbar and menus.
    private var paletteCommands: [PaletteCommand] {
        let name = terminal.name
        var commands: [PaletteCommand] = []
        func add(_ id: String, _ title: String, subtitle: String? = nil, icon: String, keywords: [String] = [],
                 available: @escaping () -> Bool = { true }, perform: @escaping () -> Void) {
            commands.append(PaletteCommand(id: "session.\(id)", title: title, subtitle: subtitle ?? name, icon: icon,
                                           keywords: keywords + ["session", name], isAvailable: available, perform: perform))
        }
        let connection = connection, reachable = reachable
        let live = { reachable && connection.connected }

        if let approval = terminal.pending_approval {
            let headline = approval.headline
            let answerable = { [self] in approvalUnavailable == nil && approvalModel.busy == nil }
            if let allow = approval.allow {
                add("approve", "Approve", subtitle: "\(headline) · \(name)", icon: "checkmark.circle",
                    keywords: ["allow", "yes", "permission", "request", allow.label], available: answerable) {
                    answerApproval(approval, choice: allow, note: nil)
                }
            }
            if let deny = approval.deny {
                add("decline", "Decline", subtitle: "\(headline) · \(name)", icon: "xmark.circle",
                    keywords: ["deny", "no", "reject", "permission", "request", deny.label], available: answerable) {
                    answerApproval(approval, choice: deny, note: nil)
                }
            }
        }

        if terminal.offersAgentMode(options: agentOptions) {
            add("mode", "Agent Mode & Model…", icon: "slider.horizontal.3",
                keywords: ["permission", "plan", "accept edits", "auto", "bypass", "model", "opus", "sonnet"], available: live) {
                showingMode = true
            }
            let agent = terminal.agentActivity?.name
            for id in TerminalAgentPermission.choices(agent: agent, current: terminal.agent_permission, options: agentOptions)
                where id != terminal.agent_permission {
                let label = TerminalAgentPermission.label(id, agent: agent)
                add("mode.\(id)", "Switch to \(label) Mode", subtitle: "\(TerminalAgentPermission.detail(id, agent: agent)) · \(name)",
                    icon: TerminalAgentPermission.icon(id), keywords: ["permission", "mode", id],
                    available: { [self] in live() && modeUnavailable == nil && agentMode.busy == nil }) {
                    changeAgentMode(permission: id, model: nil)
                }
            }
        }

        for preview in previews {
            add("preview.\(preview.port)", "Open Preview of \(preview.label)", subtitle: preview.title.map { "\($0) · \(name)" },
                icon: "globe", keywords: ["dev server", "web", "browser", "localhost", String(preview.port)]) {
                openPreview(preview)
            }
        }

        if git != nil {
            add("changes", showingChanges ? "Hide Changes" : "Show Changes", icon: "plus.forwardslash.minus",
                keywords: ["git", "diff", "commit", "push", "pull request", "branch"]) {
                showingChanges.toggle()
            }
            if git?.canRemoveWorktree == true, terminal.worktree == true {
                add("remove-worktree", "Remove Worktree…", icon: "trash", keywords: ["git", "delete", "branch", "folder"]) {
                    showingChanges = true
                    removalRequest = true
                }
            }
        }

        if terminal.conversation == true, chatSupported {
            let toChat = !showsChat
            add("view", toChat ? "Show Chat" : "Show Terminal", icon: toChat ? "bubble.left.and.bubble.right" : "terminal",
                keywords: ["chat", "terminal", "conversation", "switch", "toggle", "view"]) {
                TerminalChatChoices.shared.set(toChat, for: terminal)
            }
        }

        let restartTitle = terminal.isNativeITerm ? "Restart Pane…" : "Restart a Pane…"
        add("restart", restartTitle, icon: "arrow.clockwise", keywords: ["restore", "relaunch", "reboot"],
            available: { live() && connection.mayRestart }) {
            showRestart()
        }
        return commands
    }

    @ViewBuilder private var connectionNotices: some View {
        if let problem = connection.connected ? nil : availabilityIssue {
            Text(problem).font(.callout).foregroundStyle(.orange).padding(8)
        }
    }

    private var sessionContent: some View {
        VStack(spacing: 0) {
            if uploadingImage {
                ProgressView("Adding image…").controlSize(.small).padding(8)
            }
            if let movedTo = terminal.moved_to {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.right.circle.fill").foregroundStyle(.secondary)
                    Text("Moved to \(movedTo.host)").font(.callout.weight(.semibold))
                    if let reference = movedTo.reference, let link = resolveParent(reference) {
                        Button("Open", action: link.open).buttonStyle(.borderless)
                            .accessibilityIdentifier("moved-session-link")
                    }
                    Spacer(minLength: 0)
                    Text("This session is still running here").font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
                .background(.thinMaterial)
            }
            #if os(iOS)
            if let screenshotIssue {
                HStack {
                    Label(screenshotIssue, systemImage: "photo.badge.exclamationmark")
                    Spacer()
                    Button("Retry") { screenshotRetry += 1 }.disabled(sendingSharedScreenshot)
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(8)
            }
            #endif
            if let imageProblem {
                Label(imageProblem, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.orange).padding(8)
            }
            connectionNotices
            if terminal.isLogin, connection.connected, let url = connection.signInURL, let domain = url.host() {
                HStack {
                    Link(destination: url) {
                        Label("Open \(domain)", systemImage: "safari")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    if let code = connection.signInDeviceCode {
                        Button("Copy Code", systemImage: "doc.on.doc") {
                            #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(code, forType: .string)
                            #else
                            UIPasteboard.general.string = code
                            #endif
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
            ZStack(alignment: .topLeading) {
                renderer
                    .id(attempt)
                    // Clicking or tapping into the terminal is focusing it; the tap still reaches the terminal.
                    .simultaneousGesture(TapGesture().onEnded { focused() })
                    #if os(iOS)
                    .accessibilityHidden(terminal.isNativeITerm || historyDrag != nil || showsChat || showsChanges)
                    .allowsHitTesting((historyDrag == nil || historyDrag?.isDragging == true) && !showsChat && !showsChanges)
                    #else
                    .accessibilityHidden(terminal.isNativeITerm || showsChat || showsChanges)
                    .allowsHitTesting((!terminal.isNativeITerm || connection.youControl || canTakeInputOnTyping) && !showsChat && !showsChanges)
                    #endif
                if canFoldCommands && collapseCommands {
                    TerminalCommandFoldOverlay(folds: commandFolds, fontSize: fontSize)
                    #if os(iOS)
                        .opacity(historyDrag == nil ? 1 : 0)
                        .allowsHitTesting(historyDrag == nil)
                    #endif
                }
                if terminal.isNativeITerm {
                    ITermScreenCapture(data: connection.screenCapture)
                        #if os(iOS)
                        .accessibilityHidden(historyDrag != nil)
                        #endif
                        .allowsHitTesting(false)
                }
                connectingOverlay
                #if os(iOS)
                if let historyDrag {
                    InlineTerminalHistory(host: host, session: terminal, fontSize: fontSize, distance: historyDrag.distance) {
                        self.historyDrag = nil
                    }
                    .allowsHitTesting(!historyDrag.isDragging)
                }
                #endif
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // AppKit views no longer clip to their bounds: a terminal laid out taller than the pane (this one was sized to
            // 166 rows) must not paint over the title bar.
            .clipped()
            .overlay {
                if showsChat {
                    TerminalChatView(chat: TerminalChatStore.shared.chat(host: host, session: terminal),
                                     access: chatAccess, waitingForTerminal: chatWaitingForTerminal,
                                     agentWorking: chatAgentWorking,
                                     activity: reachable && !terminal.isLogin ? terminal.agentActivity : nil,
                                     approval: chatApproval, approvalCard: chatApprovalCard,
                                     send: sendChatMessage, interrupt: interruptAgent,
                                     openMode: chatCanChangeMode ? { showingMode = true } : nil,
                                     addImage: acceptsImage ? { showingImages = true } : nil) {
                        TerminalChatChoices.shared.set(false, for: terminal)
                    }
                }
            }
            .overlay { changesOverlay }
            #if os(macOS)
            // The approval and questions cards float over the foot of the terminal instead of taking rows from it.
            // Taking rows resized the tmux window when Codex asked something and again when it was answered, and
            // Codex's inline mode answers every resize by clearing the screen and the scrollback (CSI 2J, CSI 3J)
            // and repainting only what fits: the question panel was squeezed and the conversation left history.
            .overlay(alignment: .bottom) {
                if !showsChat { requestDocks }
            }
            #else
            .overlay(alignment: .bottom) {
                if !showsChat, historyDrag == nil, !showingComposer, connection.youControl,
                   let prompt = mobileInput.choicePrompt {
                    ViewThatFits(in: .vertical) {
                        mobileChoices(prompt).fixedSize(horizontal: false, vertical: true)
                        ScrollView { mobileChoices(prompt) }
                    }
                    .frame(maxWidth: 600, maxHeight: 220)
                    .background(MobileTerminalTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                    .padding(8)
                }
            }
            #endif
            .dropDestination(for: TerminalImage.self) { images, _ in
                guard acceptsImage, let image = images.first else { return false }
                addImage(image)
                return true
            }
            if reachable, connection.mayControl, let queued = terminal.pending_account_switch {
                TerminalQueuedSwitchNotice(queued: queued, cancel: cancelAccountSwitch)
            }
            if reachable, let banner = terminal.limitBanner {
                TerminalLimitBanner(hit: banner.hit, offer: banner.offer, working: limitWorking, issue: limitIssue,
                                    switchNow: { answerLimit(switchNow: true) }, notNow: { answerLimit(switchNow: false) })
            } else if let change = terminal.account_switch, dismissedSwitch != change.at,
                      Date.now.timeIntervalSince1970 - change.at < 30 * 60 {
                TerminalAccountSwitchNotice(change: change) { dismissedSwitch = change.at }
            }
            #if os(macOS)
            terminalStatus
            #else
            if !showsChat { requestDocks }
            if showsChat || showsChanges {
                EmptyView()
            } else if historyDrag == nil {
                MobileTerminalControls(input: mobileInput, canType: connection.youControl || canTakeInputOnTyping,
                                       hasDraft: !draft.wrappedValue.isEmpty,
                                       addImage: acceptsImage ? { showingImages = true } : nil) {
                    showingComposer = true
                }
            } else {
                Button("Back to Live", systemImage: "arrow.down.to.line") { historyDrag = nil }
                    .accessibilityIdentifier("terminal-return-to-live")
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    .background(MobileTerminalTheme.surface)
            }
            #endif
        }
        #if os(iOS)
        .background(MobileTerminalTheme.background)
        #endif
        .navigationTitle(terminal.name)
        #if os(macOS)
        .toolbarTitleMenu { switcherItems }
        #endif
        .toolbar { sessionToolbar }
        .alert("Send pasted text?", isPresented: Binding(
            get: { pendingPaste != nil },
            set: { if !$0 { pendingPaste = nil } }
        ), presenting: pendingPaste) { text in
            Button("Cancel", role: .cancel) {}
            Button("Send") { sendPaste(text) }
        } message: { _ in
            Text("This paste contains line breaks or control characters and may run commands.")
        }
        .onChange(of: isConnecting, initial: true) { _, value in connecting(value) }
        .onDisappear { connecting(false) }
        .onChange(of: canTakeInputOnTyping) { _, enabled in
            if !enabled { connection.cancelTypingHandoff() }
        }
        .onChange(of: connection.youControl) { _, hasControl in
            if !hasControl { pendingPaste = nil }
        }
        .alert("Codex Conversation", isPresented: Binding(
            get: { resumeNotice != nil }, set: { if !$0 { resumeNotice = nil } }
        )) {
            Button("OK") { resumeNotice = nil }
        } message: {
            Text(resumeNotice ?? "")
        }
        .sheet(isPresented: $showingTextSize) { textSizeSheet }
        .sheet(isPresented: $showingHistory) { TerminalHistoryView(host: host, session: terminal) }
        .sheet(isPresented: $showingImages) { TerminalImagePanel(choose: addImage) }
        .sheet(isPresented: $showingSubagents) { subagentsPanel }
        .sheet(isPresented: $showingMode) {
            TerminalAgentModePanel(session: terminal, options: agentOptions, model: agentMode,
                                   unavailable: connection.connected && connection.mayControl && reachable ? nil : modeUnavailable,
                                   change: changeAgentMode)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
        }
        .onChange(of: requestModePanel, initial: true) { _, requested in
            if requested { showingMode = true; modePanelShown() }
        }
        .sheet(isPresented: $showingJob) {
            if let id = terminal.job_id { TerminalJobDetails(host: host, id: id, resolveParent: resolveParent) }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: choicePromptAgent, initial: true) { _, agent in
            mobileInput.enableChoices(for: agent)
        }
        .sheet(isPresented: $showingComposer) {
            composer
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .task(id: scenePhase) {
            if scenePhase == .active {
                focused()
                await connection.verifyConnection()
            }
        }
        .onChange(of: connection.connected) { _, connected in
            if connected { focused() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in focused() }
        #endif
        .task(id: ScreenshotDelivery(active: canReceiveSharedScreenshot, retry: screenshotRetry)) {
            if canReceiveSharedScreenshot { await deliverSharedScreenshots() }
        }
        #endif
        .task(id: Attachment(retry: attempt, hasViewport: connection.hasViewport)) { await runAttachment() }
        .onChange(of: connection.connected) { _, connected in
            if connected {
                reconnecting = false
                diagnosis = nil
                reconnectBackoff.reset()
            }
        }
        .onChange(of: lastConfirmedAt) { _, confirmed in
            if recovery.confirmSession(at: confirmed, reachable: reachable) { reconnect() }
        }
        .onChange(of: connectionRetry) {
            if reachable, !connection.connected, connection.problem != nil {
                recovery = TerminalAttachmentRecovery()
                reconnect()
            }
        }
    }

    @ViewBuilder private var switcherItems: some View {
        Section("Recent Agents") {
            ForEach(switcher.choices) { choice in
                Button(action: choice.open) {
                    Text(choice.name)
                    if let detail = choice.detail { Text(detail) }
                }
                .accessibilityIdentifier("terminal-switch-\(choice.name)")
            }
        }
        Button("Show All…", systemImage: "list.bullet", action: switcher.showAll)
            .accessibilityIdentifier("terminal-switch-all")
    }

    @ToolbarContentBuilder private var sessionToolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .principal) {
            Menu {
                switcherItems
            } label: {
                VStack(spacing: 1) {
                    HStack(spacing: 4) {
                        Text(terminal.name).font(.headline).lineLimit(1)
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Text("\(host.name) · \(inputStatus)")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                .foregroundStyle(.primary)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Switch to another agent")
            }
            .accessibilityIdentifier("terminal-session-heading")
        }
        // The lock comes first so it never folds into the overflow. Changes, Preview and the agent mode
        // live in the menu: the phone's top bar has no room for them.
        ToolbarItemGroup(placement: .primaryAction) {
            inputAction
            chatSwitch
            sessionMenu
        }
        #else
        ToolbarItemGroup(placement: .primaryAction) {
            chatSwitch
            pullRequestChip
            changesSwitch
            inputAction
            if terminal.job_id != nil && connection.connected {
                Button("Job Details", systemImage: "list.bullet.rectangle") { showingJob = true }
                    .accessibilityIdentifier("terminal-job-details")
            }
            sessionMenu.menuIndicator(.hidden)
        }
        .terminalToolbarAppearance()
        #endif
    }

    @ViewBuilder private var inputAction: some View {
        if connection.connected && connection.mayControl {
            // An open lock: this device types. A closed lock: it only watches until it takes input.
            Button(connection.youControl ? "Release Input" : "Take Input",
                   systemImage: connection.youControl ? "lock.open" : "lock.fill") {
                if connection.youControl { connection.releaseControl() } else { connection.takeControl() }
            }
            .foregroundStyle(connection.youControl ? Color.primary : Color.orange)
            .help(connection.youControl ? "You have input. Click to release it."
                  : "Locked: \(connection.controller.map { "\($0) has input" } ?? "nobody has input"). Click to take input.")
            .accessibilityIdentifier("terminal-input-control")
        } else if connection.connected {
            Image(systemName: "lock.fill")
                .foregroundStyle(.secondary)
                .help("View only: this device may not type in this session.")
                .accessibilityLabel("View only")
        } else if !connection.connected && connection.problem != nil {
            Button("Reconnect", systemImage: "arrow.clockwise") {
                recovery = TerminalAttachmentRecovery()
                reconnect()
            }
            .disabled(!reachable)
        }
    }

    private var sessionMenu: some View {
        Menu {
            #if os(iOS)
            Text(inputStatus)
            if connection.youControl { inputAction }
            Toggle("Take Input When Focused", isOn: $takeInputOnFocus)
            Toggle("Take Input When Typing", isOn: $takeInputOnTyping)
            Button("Command Palette", systemImage: "magnifyingglass") { palette.open?() }
            if let inputCapability { Text(inputCapability) }
            if reachable, !terminal.isLogin, let activity = terminal.agentActivity {
                Text(activity.state == nil ? activity.label + " · Status not reported" : activity.label)
            }
            Divider()
            if git != nil {
                Toggle(isOn: $showingChanges) {
                    Label("Changes", systemImage: "plus.forwardslash.minus")
                }
                if let status = pullRequest.status {
                    Link(destination: status.url) {
                        Label("\(status.title) · \(status.stateLabel)", systemImage: status.symbol)
                    }
                }
            }
            ForEach(previews) { preview in
                Button("Open Preview of \(preview.label)", systemImage: "globe") { openPreview(preview) }
            }
            if git != nil || !previews.isEmpty { Divider() }
            #endif
            if let renameSession {
                Button("Rename Session", systemImage: "pencil", action: renameSession)
            }
            if let moveSession, terminal.moveBlocker == nil {
                Button("Move to Another Host…", systemImage: "arrow.right.circle", action: moveSession)
            }
            if reachable, connection.connected, terminal.offersAgentMode(options: agentOptions) {
                Button("Agent Mode & Model…", systemImage: "slider.horizontal.3") { showingMode = true }
            }
            if reachable, connection.connected, connection.mayControl, let accountChoices {
                TerminalSwitchAccountMenu(session: terminal, accounts: accountChoices, switching: accountSwitching,
                                          choose: switchAccount, cancelQueued: cancelAccountSwitch)
            }
            if !showsChat, !terminal.isNativeITerm {
                Button("Text Size", systemImage: "textformat.size") { showingTextSize = true }
            }
            if !showsChat, canFoldCommands {
                Toggle("Collapse Command Output", isOn: $collapseCommands)
                    .accessibilityIdentifier("terminal-collapse-command-output")
            }
            if connection.connected {
                if !showsChat {
                    Button("Scrollback…", systemImage: "text.magnifyingglass") { showingHistory = true }
                }
                if !showsChat, acceptsImage {
                    Button("Add Image…", systemImage: "photo", action: { showingImages = true })
                }
                if hasSubagents {
                    Button("Subagents…", systemImage: "person.2") { showingSubagents = true }
                }
                if connection.youControl {
                    if terminal.agentActivity?.name == .codex && !terminal.isNativeITerm {
                        Button("Copy Codex Resume Command", systemImage: "doc.on.doc", action: copyCodexResume)
                    }
                    if let continueOnAccount {
                        Button("Continue on Another Account…", systemImage: "arrow.left.arrow.right",
                               action: continueOnAccount)
                    }
                    if !showsChat {
                        Button("Send Ctrl-C", systemImage: "stop.circle") { connection.type(Data([0x03])) }
                    }
                }
                if let reference = host.reference(to: terminal) {
                    Button("Copy Session Reference", systemImage: "link") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(reference, forType: .string)
                        #else
                        UIPasteboard.general.string = reference
                        #endif
                    }
                }
                if let taskLink {
                    Button("Copy Link for Tasks", systemImage: "link") {
                        let markdown = "[Open in Agents](<\(taskLink.absoluteString)>)"
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(markdown, forType: .string)
                        #else
                        UIPasteboard.general.string = markdown
                        #endif
                    }
                }
                #if os(iOS)
                if terminal.job_id != nil {
                    Button("Job Details…", systemImage: "list.bullet.rectangle") { showingJob = true }
                }
                #endif
                if connection.mayRestart {
                    Button(terminal.isNativeITerm ? "Restart Pane…" : "Restart a Pane…",
                           systemImage: "arrow.clockwise", action: showRestart)
                }
                Divider()
            }
            Button("Detach", systemImage: "rectangle.portrait.and.arrow.right", action: detach)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Session Actions")
    }

    private var textSizeSheet: some View {
        TerminalSheet(title: "Text Size") {
            VStack(spacing: 16) {
                Text("\(fontSize) pt").font(.title2.monospacedDigit())
                    .accessibilityIdentifier("terminal-text-size")
                HStack {
                    Button("Smaller Text", systemImage: "minus.magnifyingglass") { changeTextSize(by: -1) }
                        .disabled(fontSize <= TerminalTextSize.range.lowerBound)
                    Button("Larger Text", systemImage: "plus.magnifyingglass") { changeTextSize(by: 1) }
                        .disabled(fontSize >= TerminalTextSize.range.upperBound)
                }
                .buttonStyle(.bordered)
                Button("Reset Text Size") { fontSize = TerminalTextSize.standard }
                    .disabled(fontSize == TerminalTextSize.standard)
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } secondary: {
        } primary: {
            Button("Done") { showingTextSize = false }
        }
        #if os(macOS)
        .frame(width: 410, height: 220)
        #else
        .presentationDetents([.medium])
        #endif
    }

    private func changeTextSize(by step: Int) {
        fontSize = TerminalTextSize.clamped(fontSize + step)
    }

    private func copyCodexResume() {
        Task {
            do {
                let command = try await TerminalHTTP.codexResumeCommand(on: host, session: terminal)
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                #else
                UIPasteboard.general.string = command
                #endif
                resumeNotice = "Command copied. Run it on the same host with the same Codex profile."
            } catch { resumeNotice = error.localizedDescription }
        }
    }

    private var acceptsImage: Bool {
        #if os(iOS)
        guard !sendingSharedScreenshot else { return false }
        #endif
        return imageUploads && connection.connected && connection.youControl && !terminal.isLogin && !uploadingImage
    }

    private func addImage(_ image: TerminalImage) {
        guard acceptsImage else { return }
        let attachment = connection
        imageProblem = nil
        uploadingImage = true
        Task {
            defer { uploadingImage = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) { try image.encoded() }.value
                let path = try await TerminalHTTP.uploadImage(data, to: host, session: terminal)
                guard connection === attachment, attachment.youControl else {
                    throw TerminalHostError.detail("Input control changed before the image could be inserted.")
                }
                sendPaste(quotedImagePath(path))
            } catch { imageProblem = error.localizedDescription }
        }
    }

    private func quotedImagePath(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "' "
    }

    #if os(iOS)
    private var canReceiveSharedScreenshot: Bool {
        scenePhase == .active && imageUploads && connection.connected && connection.youControl &&
            !terminal.isLogin && terminal.job_id == nil && !uploadingImage
    }

    private struct ScreenshotDelivery: Equatable {
        let active: Bool
        let retry: Int
    }

    private func deliverSharedScreenshots() async {
        guard !sendingSharedScreenshot else { return }
        sendingSharedScreenshot = true
        screenshotIssue = nil
        defer { sendingSharedScreenshot = false }
        do {
            let attachment = connection
            while !Task.isCancelled,
                  let (file, screenshot) = try TerminalScreenshotInbox.next(hostID: host.id, session: terminal.stableIdentity) {
                let path = try await TerminalHTTP.uploadImage(screenshot.png, to: host, session: terminal)
                try Task.checkCancellation()
                guard connection === attachment, attachment.youControl else { return }
                let payload = try mobileInput.draftPayload(quotedImagePath(path), submit: false, native: terminal.isNativeITerm)
                guard await attachment.sendDraft(payload) else { throw TerminalDraftError.delivery }
                try TerminalScreenshotInbox.finish(file)
            }
        } catch TerminalScreenshotInbox.Failure.unavailable {
            // Builds without an app group have no share inbox.
        } catch {
            if !Task.isCancelled { screenshotIssue = error.localizedDescription }
        }
    }
    #endif

    private var hasSubagents: Bool {
        reachable && terminal.agentActivity?.roster.isEmpty == false
    }

    private var subagentsPanel: some View {
        TerminalSubagentsPanel(sessionName: terminal.name, roster: hasSubagents ? terminal.agentActivity?.roster ?? [] : [])
    }

    @ViewBuilder private func sessionSubagentCount(_ activity: TerminalAgentActivity) -> some View {
        if let summary = activity.subagentsLabel {
            let count = Label("\(activity.subagentCount)", systemImage: "person.2")
                .monospacedDigit()
                .fixedSize()
            if activity.roster.isEmpty {
                count.accessibilityLabel(summary)
            } else {
                Button { showingSubagents = true } label: { count }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show subagents")
                    .accessibilityValue(summary)
            }
        }
    }

    private var renderer: TerminalRenderer {
        #if os(macOS)
        TerminalRenderer(connection: connection, nativePaste: terminal.isNativeITerm ? pasteIntoNative : nil,
                         signIn: terminal.isLogin, fontSize: fontSize,
                         commandFolds: commandFolds, collapseCommands: canFoldCommands && collapseCommands,
                         takeInputOnTyping: canTakeInputOnTyping, chatShown: showsChat)
        #else
        TerminalRenderer(connection: connection, nativePaste: terminal.isNativeITerm ? pasteIntoNative : nil,
                         signIn: terminal.isLogin, fontSize: fontSize,
                         commandFolds: commandFolds, collapseCommands: canFoldCommands && collapseCommands,
                         takeInputOnTyping: canTakeInputOnTyping, mobileInput: mobileInput,
                         isShowingHistory: historyDrag?.isDragging == false || showsChat,
                         onPinch: terminal.isNativeITerm ? nil : zoomText,
                         onHistoryDrag: connection.connected ? updateHistoryDrag : nil)
        #endif
    }

    private func runAttachment() async {
        let current = connection
        if !terminal.isNativeITerm, !current.connected { Task { await TerminalScreenBackdrop.refresh(host: host, session: terminal) } }
        // Links to the session's own machine open in the preview; others take the system's route.
        current.openLocalLink = { url in
            guard TerminalPreviewAddress.isLoopback(url.host()) else { return false }
            linkRequest = url
            return true
        }
        guard current.hasViewport else { return }
        let initialInput = requestInitialInput && attempt == 0
        var requestInput = initialInput || wantsRestoredInput
        #if os(macOS)
        requestInput = requestInput || (autoInput && attempt == 0)
        #endif
        await current.run(host: host, target: terminal, requestInput: requestInput)
        guard !Task.isCancelled, connection === current else { return }
        if current.replaced {
            // Retrying this session cannot work: it no longer exists. Let the workspace find the one that continues it.
            sessionReplaced()
            return
        }
        recovery.ended(wasConnected: current.wasConnected, at: .now)
        // Attach again without waiting for the inventory to say the host is back.
        if current.wasConnected { reconnectBackoff.reset() }
        // After a few failed tries ask the host what is wrong, and say so with a card instead of a spinner.
        if reconnectBackoff.failures >= 3, !reconnectBackoff.keepsTrying, diagnosis == nil {
            diagnosis = await TerminalDiagnosis.run(host: host, session: terminal, attachError: current.problem)
            guard !Task.isCancelled, connection === current else { return }
        }
        let delay = reconnectBackoff.nextDelay()
        reconnecting = true
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        guard !Task.isCancelled, connection === current, !current.connected else { return }
        reconnect()
    }

    private var connectingOverlay: some View {
        TerminalConnectingOverlay(
            hostName: host.name, sessionName: terminal.name,
            backdropKey: TerminalScreenBackdrop.key(host: host, session: terminal), fontSize: fontSize,
            active: !connection.connected && !showsChat, reconnecting: reconnecting,
            problem: connection.connected ? nil : connection.problem,
            retry: { recovery = TerminalAttachmentRecovery(); reconnect() },
            card: connection.connected ? nil : diagnosis,
            cardActions: diagnosis.map { TerminalProblemCard.actions(for: $0, canWake: canWake) } ?? [],
            perform: performProblemAction)
    }

    private func performProblemAction(_ action: TerminalProblemAction) {
        switch action {
        case .tryAgain:
            diagnosis = nil
            reconnectBackoff.reset()
            recovery = TerminalAttachmentRecovery()
            reconnect()
        case .keepTrying:
            diagnosis = nil
            reconnectBackoff.keepTrying()
            recovery = TerminalAttachmentRecovery()
            reconnect()
        case .openReadOnly: showingHistory = true
        case .close: detach()
        case .wake, .hostSettings, .restore, .startNew, .pairAgain: problemAction(action)
        }
    }

    private func reconnect() {
        if connection.wasConnected { wantsRestoredInput = connection.restoreInput }
        connection = TerminalConnection()
        attempt += 1
    }

    #if os(macOS)
    private var terminalStatus: some View {
        HStack(spacing: 12) {
            Label(terminal.isNativeITerm ? "iTerm2" : "tmux", systemImage: "terminal")
            Label(host.name, systemImage: host.displayIcon)
                .foregroundStyle(host.displayColor)
                .lineLimit(1)
            if let projectName { Text(projectName).foregroundStyle(.secondary).lineLimit(1) }
            if let inputCapability {
                Text(inputCapability).foregroundStyle(.secondary).lineLimit(1).help(inputCapability)
            }
            if reachable, !terminal.isLogin, let activity = terminal.agentActivity {
                TerminalAgentBadge(activity: activity, showSubagents: false)
                sessionSubagentCount(activity)
                modeChip
            }
            previewControl(compact: false)
            Spacer()
            HStack(spacing: 6) {
                Circle().fill(connection.connected ? Color.green : Color.orange).frame(width: 6, height: 6)
                Text(connection.connected ? inputStatus : "Disconnected")
                    .lineLimit(1)
            }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(TerminalChrome.chrome)
    }
    #endif

    private func pasteIntoNative(_ text: String) {
        guard connection.youControl, !text.isEmpty else { return }
        if text.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7f...0x9f).contains($0.value) }) {
            pendingPaste = text
        } else {
            sendPaste(text)
        }
    }

    #if os(iOS)
    private func updateHistoryDrag(_ drag: TerminalHistoryDrag) {
        historyDrag = !drag.isDragging && drag.distance == 0 ? nil : drag
    }

    private var choicePromptAgent: TerminalAgentName? {
        guard connection.youControl, !terminal.isNativeITerm,
              let agent = terminal.agentActivity?.name,
              (agentOptions?.capabilities ?? agent.builtinCapabilities).approvals else { return nil }
        return agent
    }

    private func mobileChoices(_ prompt: TerminalChoicePrompt) -> some View {
        MobileTerminalChoices(prompt: prompt) { option in
            mobileInput.choose(option, in: prompt)
        } confirm: {
            mobileInput.confirm(prompt)
        }
        .padding(10)
    }

    private var composer: MobileTerminalComposer {
        let takeControl: (() -> Void)?
        if connection.connected && connection.mayControl && !connection.youControl {
            takeControl = { connection.takeControl() }
        } else {
            takeControl = nil
        }
        return MobileTerminalComposer(sessionName: terminal.name, signIn: terminal.isLogin,
                                      inputStatus: inputStatus, canType: connection.youControl,
                                      input: mobileInput, takeControl: takeControl, draft: draft, send: sendMobileDraft)
    }

    private func zoomText(scale: CGFloat) {
        guard scale.isFinite, abs(scale - 1) >= 0.08 else { return }
        let factor = max(0.6, min(1.6, Double(scale)))
        fontSize = TerminalTextSize.clamped(Int((Double(fontSize) * factor).rounded()))
    }

    private func sendMobileDraft(_ text: String, submit: Bool) async throws {
        let payload = try mobileInput.draftPayload(text, submit: submit, native: terminal.isNativeITerm)
        guard await connection.sendDraft(payload) else { throw TerminalDraftError.delivery }
    }
    #endif

    private func sendPaste(_ text: String) {
        #if os(iOS)
        if !terminal.isNativeITerm {
            mobileInput.paste(text)
            return
        }
        #endif
        connection.type(Data(text.utf8))
    }

    private struct Attachment: Equatable {
        let retry: Int
        let hasViewport: Bool
    }
}

// MARK: Command palette

extension TerminalBrowser {
    /// Opens the palette, or closes it. Ignored while a sheet of the browser is up, as the session shortcuts are.
    fileprivate func togglePalette() {
        if showingPalette { showingPalette = false; return }
        #if os(macOS)
        guard !adding, !showingServerMode, starting == nil, restartTarget == nil, renameTarget == nil, closeTarget == nil,
              showingStats == nil, editingAppearance == nil, editingWakeRelay == nil, settingUpAgents == nil,
              folderEdit == nil, !showingUsage else { return }
        #endif
        paletteRecents = PaletteRecents.load().ids
        showingPalette = true
    }

    fileprivate func runPalette(_ command: PaletteCommand) {
        PaletteRecents.load().recording(command.id).save()
        showingPalette = false
        #if os(iOS)
        afterPalette = command.perform
        #else
        DispatchQueue.main.async(execute: command.perform)
        #endif
    }

    /// Everything the palette can do from the browser's side: jump to a session, start one, host actions, and the
    /// actions on the open session that the sidebar's context menu has. The open pane adds its own (see `SessionPane`).
    fileprivate var paletteCommands: [PaletteCommand] {
        var commands: [PaletteCommand] = []
        let manyHosts = hosts.count > 1
        let order = sidebarOrder

        // The open session.
        if let selection, let host = hosts.first(where: { $0.id == selection.hostID }), let state = states[host.id],
           let session = state.sessions.first(where: { SessionSelection(hostID: host.id, session: $0) == selection }) {
            let context = manyHosts ? "\(session.name) · \(host.name)" : session.name
            if !session.isLogin, session.job_id == nil {
                commands.append(PaletteCommand(
                    id: "session.close", title: "Close Session", subtitle: context, icon: "xmark.circle",
                    keywords: ["end", "kill", "quit", "session"],
                    isAvailable: { state.sessionClose == true && state.canAttach(to: session) }) {
                    closeTarget = SessionTarget(host: host, session: session)
                })
            }
            if canMove(session, from: host, in: state) {
                for item in moveTargets(for: session, from: host) where item.reason == nil {
                    commands.append(PaletteCommand(
                        id: "session.move-host.\(item.host.id.uuidString)", title: "Move to \(item.host.name)…", subtitle: context,
                        icon: "arrow.right.circle", keywords: ["move", "transfer", "host", "send", "session", item.host.name],
                        isAvailable: { session.moveBlocker == nil }) {
                        movePreferred = item.host.id
                        moveTarget = SessionTarget(host: host, session: session)
                    })
                }
            }
            let folders = order.folders(on: host.id)
            let current = order.folder(of: session, on: host.id)
            for folder in folders where folder.id != current {
                commands.append(PaletteCommand(
                    id: "session.move.\(folder.id.uuidString)", title: "Move to Folder “\(folder.name)”", subtitle: context,
                    icon: "folder", keywords: ["move", "folder", "group", "sidebar", folder.name]) {
                    moveSession(session, to: folder.id, on: host)
                })
            }
            commands.append(PaletteCommand(
                id: "session.move.new", title: "Move to New Folder…", subtitle: context, icon: "folder.badge.plus",
                keywords: ["move", "folder", "group", "new", "sidebar"]) {
                folderEdit = TerminalFolderEdit(hostID: host.id, moving: session)
            })
            if current != nil {
                commands.append(PaletteCommand(
                    id: "session.move.none", title: "Remove from Folder", subtitle: context, icon: "arrow.up.left.square",
                    keywords: ["move", "folder", "ungroup", "sidebar"]) {
                    moveSession(session, to: nil, on: host)
                })
            }
        }

        // New sessions.
        let startable = destinations
        if !startable.isEmpty {
            commands.append(PaletteCommand(id: "new.session", title: "New Session", subtitle: nil, icon: "terminal",
                                           keywords: ["start", "create", "open", "shell"]) {
                starting = NewSessionDestinations(choices: startable)
            })
            for destination in startable {
                for agent in destination.agents {
                    let name = Self.agentName(agent)
                    var variants: [(label: String?, launch: AgentLaunch)] = [(nil, AgentLaunch(tool: agent.id))]
                    if agent.accounts.count > 1 {
                        variants += agent.accounts.map { ($0.name, AgentLaunch(tool: agent.id, account: $0.id)) }
                    }
                    for variant in variants {
                        let title = ["New", name, variant.label, "session"].compactMap { $0 }.joined(separator: " ")
                        commands.append(PaletteCommand(
                            id: "new.session.\(destination.id.uuidString).\(agent.id).\(variant.launch.account ?? "")",
                            title: title, subtitle: manyHosts ? destination.host.name : nil, icon: "plus.circle",
                            keywords: ["start", "create", agent.id, agent.name, destination.host.name] + (variant.label.map { [$0, "account"] } ?? [])) {
                            starting = NewSessionDestinations(choices: startable, preferredHost: destination.id,
                                                              preset: variant.launch)
                        })
                    }
                }
            }
        }
        if let recentRestart {
            commands.append(PaletteCommand(
                id: "restart.last", title: "Last Restart", subtitle: recentRestart.session.name, icon: "clock.arrow.circlepath",
                keywords: ["restart", "again", "relaunch", "restore"]) {
                restartTarget = recentRestart
            })
        }
        for host in hosts {
            guard let state = states[host.id], state.problem == nil, let projects = state.projects,
                  let recovered = state.recoverable else { continue }
            let closed = recovered.filter { $0.interrupted_by_reboot != true }
                .sorted { ($0.last_used_at ?? 0) > ($1.last_used_at ?? 0) }.prefix(10)
            for source in closed {
                commands.append(PaletteCommand(
                    id: "restore.\(host.id.uuidString).\(source.id)", title: "Restore \(source.name)",
                    subtitle: manyHosts ? host.name : "Closed session", icon: "arrow.clockwise",
                    keywords: ["closed", "reopen", "recover", "managed", host.name]) {
                    starting = NewSessionDestinations(choices: [SessionDestination(host: host, projects: projects)],
                                                      recovery: source)
                })
            }
        }
        commands.append(PaletteCommand(id: "folder.new", title: "New Folder…", subtitle: nil, icon: "folder.badge.plus",
                                       keywords: ["group", "sidebar", "create"],
                                       isAvailable: { !hosts.isEmpty }) {
            if hosts.count == 1, let host = hosts.first {
                folderEdit = TerminalFolderEdit(hostID: host.id)
            } else if let host = hosts.first(where: { $0.id == selection?.hostID }) ?? hosts.first {
                folderEdit = TerminalFolderEdit(hostID: host.id)
            }
        })

        // Hosts.
        for host in hosts {
            let state = states[host.id]
            let connected = state?.problem == nil
            let subtitle = manyHosts ? host.name : nil
            if connected, !(state?.agents ?? []).isEmpty {
                commands.append(PaletteCommand(id: "host.setup.\(host.id.uuidString)", title: "Agent Setup", subtitle: subtitle,
                                               icon: "person.badge.key",
                                               keywords: ["claude", "codex", "hooks", "accounts", "instructions", host.name]) {
                    settingUpAgents = host
                })
            }
            if connected {
                commands.append(PaletteCommand(id: "host.stats.\(host.id.uuidString)", title: "Device Stats", subtitle: subtitle,
                                               icon: "gauge.with.dots.needle.33percent",
                                               keywords: ["cpu", "memory", "disk", "battery", "version", host.name]) {
                    showingStats = host
                })
            }
        }
        commands.append(PaletteCommand(id: "usage", title: "Agent Usage", subtitle: nil, icon: "chart.pie",
                                       keywords: ["limits", "quota", "claude", "codex", "resets", "subscription"],
                                       isAvailable: { !usageHosts.isEmpty }) {
            usageBar.expanded = false
            showingUsage = true
        })
        commands.append(PaletteCommand(id: "crews", title: "Crews", subtitle: nil, icon: "person.3",
                                       keywords: ["crew", "master", "slave", "agents", "board", "team"],
                                       isAvailable: { !crewAgents.isEmpty }) { showingCrews = true })
        commands.append(PaletteCommand(id: "host.add", title: "Add Host", subtitle: nil, icon: "desktopcomputer",
                                       keywords: ["pair", "connect", "server", "device"]) { adding = true })
        #if os(macOS)
        commands.append(PaletteCommand(id: "server-mode", title: "Server Mode", subtitle: nil, icon: "server.rack",
                                       keywords: ["share", "this mac", "host", "remote", "pairing"]) { showingServerMode = true })
        commands.append(PaletteCommand(id: "sessions.next", title: "Next Session", subtitle: nil, icon: "chevron.down",
                                       keywords: ["switch", "down"], shortcut: "⌥⌘↓") { navigateSessions(1) })
        commands.append(PaletteCommand(id: "sessions.previous", title: "Previous Session", subtitle: nil, icon: "chevron.up",
                                       keywords: ["switch", "up"], shortcut: "⌥⌘↑") { navigateSessions(-1) })
        #endif
        commands.append(PaletteCommand(id: "group-by-project", title: groupByProject ? "Show Flat List" : "Group by Project",
                                       subtitle: nil, icon: groupByProject ? "list.bullet" : "folder",
                                       keywords: ["sidebar", "sessions", "projects", "flat", "list", "toggle"],
                                       isAvailable: { states.values.contains(where: \.canGroupByProject) }) {
            groupByProject.toggle()
        })
        let placement = usageBar.placement
        commands.append(PaletteCommand(id: "usage-bar.dock", title: "Dock Usage Bar to Sidebar", subtitle: nil, icon: "sidebar.left",
                                       keywords: ["notch", "gauges", "bar", "place", "dock"],
                                       isAvailable: { placement != .docked }) { usageBar.move(to: .docked) })
        commands.append(PaletteCommand(id: "usage-bar.left", title: "Move Usage Bar to Left Edge",
                                       subtitle: nil, icon: "rectangle.lefthalf.inset.filled",
                                       keywords: ["notch", "gauges", "bar", "place", "dock", "fold"],
                                       isAvailable: { placement != .left }) { usageBar.move(to: .left) })
        commands.append(PaletteCommand(id: "usage-bar.right", title: "Move Usage Bar to Right Edge",
                                       subtitle: nil, icon: "rectangle.righthalf.inset.filled",
                                       keywords: ["notch", "gauges", "bar", "place", "dock", "fold"],
                                       isAvailable: { placement != .right }) { usageBar.move(to: .right) })

        // Every session on every host, last: they are many, and the query is what finds them.
        for host in hosts {
            guard let state = states[host.id] else { continue }
            let folders = order.folders(on: host.id)
            for session in orderedSessions(on: host, state: state) {
                let identity = SessionSelection(hostID: host.id, session: session)
                let folder = order.folder(of: session, on: host.id).flatMap { id in folders.first { $0.id == id }?.name }
                let project = session.projectID.flatMap { id in state.projects?.first { $0.id == id } }
                let projectName = session.projectID.map { state.projectName(for: $0) }
                let agent = session.agentActivity?.name?.label
                let context = [host.name, folder, projectName, session.branch, agent].compactMap { $0 }
                commands.append(PaletteCommand(
                    id: "jump.\(host.id.uuidString).\(session.stableIdentity.joined(separator: "."))",
                    title: session.name, subtitle: context.joined(separator: " · "), icon: session.isLogin ? "person.badge.key" : "terminal",
                    keywords: context + [session.agent_name, project?.directory].compactMap { $0 },
                    isAvailable: { selection != identity && state.canOpen(session) }) {
                    select(session, on: host)
                })
            }
        }
        return commands
    }

    fileprivate static func agentName(_ agent: TerminalAgentOption) -> String {
        switch agent.id {
        case "claude": "Claude"
        default: agent.name
        }
    }
}

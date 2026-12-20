import SwiftUI
import Security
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
    @ViewBuilder func mobileTerminalRows() -> some View {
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
    #endif

    var body: some Scene {
        #if os(macOS)
        WindowGroup {
            if #available(macOS 15, *) {
                TerminalBrowser().environment(appDelegate.serverMode)
                    .containerBackground(TerminalChrome.chrome, for: .window)
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            } else {
                TerminalBrowser().environment(appDelegate.serverMode)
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
    @AppStorage(TerminalNotifications.finishedKey) private var notifyFinished = true
    @Environment(MacServerMode.self) private var serverMode
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var issue: String?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Toggle("Open Terminal at Login", isOn: Binding(
                get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                set: setLogin
            ))
            if loginStatus == .requiresApproval {
                Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
            Toggle("Reopen Terminal After a Crash", isOn: $reopenAfterCrash)
            if let issue = serverMode.crashWatchProblem { Text(issue).foregroundStyle(.orange) }
            Toggle("Reopen Last Session", isOn: $reopen)
            Text("Reconnects to your last session. After this Mac restarts, it can reopen a managed session as a fresh shell.")
                .foregroundStyle(.secondary)
            if let issue { Text(issue).foregroundStyle(.orange) }

            Section("Live Terminal") {
                Toggle("Collapse Command Output", isOn: $collapseCommands)
            }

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

private extension FocusedValues {
    var navigateTerminalSessions: ((Int) -> Void)? {
        get { self[TerminalSessionNavigationKey.self] }
        set { self[TerminalSessionNavigationKey.self] = newValue }
    }
}

private struct TerminalSessionCommands: Commands {
    static let autoInputKey = "terminal.autoInput"
    @FocusedValue(\.navigateTerminalSessions) private var navigate
    @AppStorage(TerminalTextSize.preferenceKey) private var fontSize = TerminalTextSize.standard
    @AppStorage(Self.autoInputKey) private var autoInput = true

    var body: some Commands {
        CommandMenu("Sessions") {
            Button("Previous Session") { navigate?(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(navigate == nil)
            Button("Next Session") { navigate?(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(navigate == nil)
            Toggle("Take Input When Opening Sessions", isOn: $autoInput)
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

private struct HostViewState: Codable {
    var sessions: [TerminalSession] = []
    var problem: String?
    var needsKeychainAccess: Bool?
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
}

struct TerminalBrowser: View {
    private struct SessionTarget: Identifiable {
        let id = UUID()
        let host: TerminalHost
        let session: TerminalSession
    }
    private struct ProjectGroup: Hashable {
        let hostID: UUID
        let projectID: String
    }
    @AppStorage("terminal.hosts") private var stored = Data()
    @AppStorage("terminal.sidebarOrder") private var storedSidebarOrder = Data()
    @AppStorage("terminal.inventory") private var cachedInventory = Data()
    @AppStorage("terminal.groupByProject") private var groupByProject = false
    @AppStorage(LastTerminalRestart.storageKey) private var lastRestart = Data()
    @State private var states: [UUID: HostViewState] = [:]
    @State private var deviceStats: [UUID: TerminalDeviceStats] = [:]
    @State private var selection: SessionSelection?
    @State private var requestedInput: SessionSelection?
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
    @State private var restartTarget: SessionTarget?
    @State private var renameTarget: SessionTarget?
    @State private var closeTarget: SessionTarget?
    @State private var showingStats: TerminalHost?
    @State private var editingAppearance: TerminalHost?
    @State private var settingUpAgents: TerminalHost?
    @State private var editingWakeRelay: TerminalHost?
    private enum WakePhase: String {
        case requesting = "Contacting wake relay…"
        case connecting = "Wake sent. Waiting for host…"
    }
    @State private var wakingHosts: [UUID: WakePhase] = [:]
    @State private var wakeProblems: [UUID: String] = [:]
    @State private var appearanceAfterStats: TerminalHost?
    @State private var preferredCompactColumn = NavigationSplitViewColumn.sidebar
    @State private var inventoryRevision: [UUID: Int] = [:]
    @State private var sessionLinkRequest: URL?
    @State private var sessionLinkWork: Task<Void, Never>?
    @State private var problem: String?
    #if os(iOS)
    @Environment(\.scenePhase) private var browserScenePhase
    #endif
    #if os(macOS)
    @Environment(MacServerMode.self) private var serverMode
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showingServerMode = false
    @State private var showingFavorites = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draggedHost: UUID?
    @State private var draggedSession: TerminalSidebarSessionDrag?
    @State private var selectedInitialSession = false
    @AppStorage("terminal.favoriteSessions") private var storedFavorites = Data()
    @AppStorage(TerminalStartupSettings.reopenKey) private var reopenLastSession = false
    @AppStorage("terminal.lastOpenedSession") private var lastOpenedSession = Data()
    #endif

    private var savedHosts: [TerminalHost] { (try? JSONDecoder().decode([TerminalHost].self, from: stored)) ?? [] }

    private var sidebarOrder: TerminalSidebarOrder {
        (try? JSONDecoder().decode(TerminalSidebarOrder.self, from: storedSidebarOrder)) ?? TerminalSidebarOrder()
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
                                      agentSetup: agentSetupContext(for: host))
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
                                 differingHosts: differing) { agents in
            inventoryRevision[host.id, default: 0] += 1
            states[host.id]?.agents = agents
            saveInventory()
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

    private var visibleHosts: [TerminalHost] {
        #if os(macOS)
        if showingFavorites {
            let favorites = favoriteSessions
            return hosts.filter { host in
                states[host.id]?.sessions.contains { favorites.contains(favoriteKey($0, on: host)) } == true
            }
        }
        #endif
        return hosts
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
        let devices = visibleHosts
        let deviceOrder = devices.map(\.id)
        ForEach(devices) { host in
            #if os(macOS)
            hostHeader(host, canReorder: deviceOrder.count > 1)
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
                    rows(for: host).listRowBackground(MobileTerminalTheme.surface)
                }
            } header: {
                hostHeader(host)
            }
            #endif
        }
    }

    private func hostHeader(_ host: TerminalHost, canReorder: Bool = false) -> some View {
        HStack(spacing: 8) {
            Button {
                if collapsed.remove(host.id) == nil { collapsed.insert(host.id) }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: host.displayIcon).foregroundStyle(host.displayColor)
                    Text(host.name)
                        .lineLimit(1)
                        #if os(macOS)
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                        #else
                        .foregroundStyle(.primary)
                        #endif
                    #if os(macOS)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(collapsed.contains(host.id) ? -90 : 0))
                    #else
                    Image(systemName: collapsed.contains(host.id) ? "chevron.right" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                    #endif
                }
                #if os(macOS)
                .font(.callout)
                #else
                .font(.subheadline.weight(.semibold))
                #endif
                .textCase(nil)
                .contentShape(Rectangle())
            }
            .contextMenu { hostActions(for: host) }
            #if os(macOS)
            .modifier(TerminalSidebarDrag(type: TerminalSidebarSessionDrag.deviceType, item: host.id,
                                          title: host.name, icon: host.displayIcon, tint: host.displayColor, enabled: canReorder) {
                draggedHost = host.id
            })
            #endif
            #if os(iOS)
            Spacer()
            #endif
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
            #endif
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .padding(.vertical, 3)
        #endif
    }

    @ViewBuilder private func hostActions(for host: TerminalHost) -> some View {
        if destinations.contains(where: { $0.id == host.id }) {
            Button("New Session", systemImage: "terminal") {
                starting = NewSessionDestinations(choices: destinations, preferredHost: host.id)
            }
        }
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
                    .disabled(wakingHosts[host.id] != nil)
            }
            Button("Wake Relay Settings", systemImage: "bolt.horizontal.circle") { editingWakeRelay = host }
        }
        Button("Remove Host", systemImage: "trash", role: .destructive) { remove(host) }
    }

    @ViewBuilder private func recoveryMenu(_ title: String, sessions: [RecoverableTerminalSession],
                                           host: TerminalHost, projects: [TerminalProject]) -> some View {
        if !sessions.isEmpty {
            Menu(title, systemImage: "clock.arrow.circlepath") {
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
                }
            }
        }
    }

    @ViewBuilder private var workspaceDetail: some View {
        if let selection, let host = hosts.first(where: { $0.id == selection.hostID }),
           let state = states[host.id],
           let target = state.sessions.first(where: { SessionSelection(hostID: host.id, session: $0) == selection }) {
            SessionPane(host: host, terminal: target, projectName: target.projectID.map { state.projectName(for: $0) },
                        reachable: state.canAttach(to: target), availabilityIssue: state.issue(for: target),
                        imageUploads: state.imageUploads == true,
                        lastConfirmedAt: state.sourceLastSeen?[target.socket],
                        requestInitialInput: selection == requestedInput,
                        resolveParent: parentLink, taskLink: taskLink(for: target, on: host), detach: detachSelection,
                        renameSession: canRename(target, in: state) ? {
                            renameTarget = SessionTarget(host: host, session: target)
                        } : nil,
                        showRestart: { restartTarget = SessionTarget(host: host, session: target) })
                .id(selection)
                #if os(iOS)
                .environment(\.terminalDraft, Binding(
                    get: { terminalDrafts[selection] ?? "" },
                    set: { text in terminalDrafts[selection] = text.isEmpty ? nil : text }
                ))
                #endif
        } else {
            VStack(spacing: 0) {
                ContentUnavailableView("Choose a Session", systemImage: "terminal",
                                       description: Text("Open a running terminal from the sidebar."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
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
                    sessionSections
                }
            }
            .environment(\.editMode, .constant(sidebarReordering == nil ? .inactive : .active))
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(MobileTerminalTheme.background)
            .navigationTitle("Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .navigationSplitViewColumnWidth(min: 220, ideal: 268)
            .toolbar {
                if sidebarReordering != nil {
                    ToolbarItem {
                        Button("Done") { sidebarReordering = nil }.fontWeight(.semibold)
                    }
                } else if !hosts.isEmpty {
                    ToolbarItem {
                        Menu("Reorder Sidebar", systemImage: "arrow.up.arrow.down") {
                            Button("Reorder Devices") { sidebarReordering = .devices }
                                .disabled(hosts.count < 2)
                            Button("Reorder Sessions") { sidebarReordering = .sessions }
                                .disabled(!states.values.contains { $0.sessions.count >= 2 })
                        }
                    }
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
                            Button("Add Host", systemImage: "desktopcomputer") { adding = true }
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
    private var macSelection: Binding<SessionSelection?> {
        Binding(get: { selection }, set: { target in
            guard let target, target != selection,
                  let host = hosts.first(where: { $0.id == target.hostID }),
                  let state = states[host.id],
                  let session = state.sessions.first(where: { SessionSelection(hostID: host.id, session: $0) == target }),
                  state.canAttach(to: session) else { return }
            select(session, on: host)
        })
    }

    private var macWorkspace: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            List(selection: macSelection) {
                Section {
                    Button {
                        showingFavorites = false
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

                    Toggle(isOn: $showingFavorites) {
                        Label {
                            Text("Favorites").font(.body.weight(.medium))
                        } icon: {
                            Image(systemName: showingFavorites ? "star.fill" : "star")
                                .foregroundStyle(.yellow)
                                .frame(width: 20)
                        }
                    }
                    .toggleStyle(.button)
                    .buttonStyle(.plain)
                    .selectionDisabled()
                }

                Section(showingFavorites ? "Favorite Sessions" : "Hosts") {
                    sessionSections
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Theme.sidebar.ignoresSafeArea())
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
            .safeAreaInset(edge: .bottom, spacing: 0) { macSidebarFooter }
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

    private var macSidebarFooter: some View {
        HStack {
            Menu {
                if !destinations.isEmpty {
                    Button("New Session", systemImage: "terminal") {
                        starting = NewSessionDestinations(choices: destinations)
                    }
                    signInAction
                }
                Button("Add Host", systemImage: "desktopcomputer") { adding = true }
                if states.values.contains(where: \.canGroupByProject) {
                    Button(groupByProject ? "Show Flat List" : "Group by Project",
                           systemImage: "folder") { groupByProject.toggle() }
                }
                if let recentRestart {
                    Button("Last Restart", systemImage: "clock.arrow.circlepath") { restartTarget = recentRestart }
                }
            } label: {
                Label(destinations.isEmpty ? "Add Host" : "New Session", systemImage: "plus").font(.callout)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityIdentifier("terminal-add-menu")

            Spacer()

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
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.sidebar)
    }

    private func favoriteKey(_ target: TerminalSession, on host: TerminalHost) -> [String] {
        [host.id.uuidString, target.socket, target.id, target.generation]
    }

    private var favoriteSessions: Set<[String]> {
        (try? JSONDecoder().decode(Set<[String]>.self, from: storedFavorites)) ?? []
    }

    private func toggleFavorite(_ key: [String]) {
        var favorites = favoriteSessions
        if favorites.remove(key) == nil { favorites.insert(key) }
        if let encoded = try? JSONEncoder().encode(favorites) { storedFavorites = encoded }
    }
    #endif

    var body: some View {
        #if os(macOS)
        let workspace = macWorkspace
        #else
        let workspace = mobileWorkspace
        #endif
        workspace
        .preferredColorScheme(.dark)
        .onChange(of: selection) { _, selected in
            if selected != requestedInput { requestedInput = nil }
        }
        #if os(macOS)
        .focusedSceneValue(\.navigateTerminalSessions, navigateSessions)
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
        .sheet(item: $starting) { menu in
            NewTerminalSession(destinations: menu.choices, preferredHost: menu.preferredHost,
                               recovery: menu.recovery, signIn: menu.signIn,
                               openExisting: openExistingSession) { host, session in
                if let source = menu.recovery {
                    states[host.id]?.recoverable?.removeAll { $0.id == source.id }
                }
                didCreate(host, session)
            }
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
        .alert("Terminal Hosts", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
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
        .task(id: stored) {
            restoreInventory()
            while !Task.isCancelled {
                await refresh(hosts)
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
        #if os(iOS)
        .onChange(of: browserScenePhase) { _, phase in
            if phase == .active { Task { await refresh(hosts) } }
        }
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
            problem = "This Terminal session is no longer available on \(host.name)."
            return
        }
        showingFavorites = false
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
            problem = "This Terminal session link is invalid."
            return
        }
        #if os(macOS)
        if host(for: reference) == nil { await serverMode.refreshRemoteAddress() }
        #endif
        guard !Task.isCancelled, sessionLinkRequest == url else { return }
        guard let host = host(for: reference) else {
            problem = "Pair this device with the host address used by the Terminal session link."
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
                problem = "This Terminal session is no longer available on \(host.name)."
                return
            }
            inventoryRevision[host.id, default: 0] += 1
            applyInventory(inventory, hostID: host.id)
            #if os(macOS)
            showingFavorites = false
            #endif
            select(session, on: host)
            saveInventory()
        } catch {
            if !Task.isCancelled, sessionLinkRequest == url { problem = error.localizedDescription }
        }
    }

    @ViewBuilder private func rows(for host: TerminalHost) -> some View {
        #if os(macOS)
        if showingFavorites {
            if let state = states[host.id] {
                let favorites = orderedSessions(on: host, state: state)
                    .filter { favoriteSessions.contains(favoriteKey($0, on: host)) }
                sessionRows(favorites, on: host, state: state)
            }
        } else {
            allRows(for: host)
        }
        #else
        allRows(for: host)
        #endif
    }

    @ViewBuilder private func allRows(for host: TerminalHost) -> some View {
        if let state = states[host.id] {
            sessionRows(on: host, state: state)
            if let issue = state.problem {
                availabilityRow(issue, lastSeen: state.lastSeen)
                if host.wakeRelayURL != nil {
                    if let phase = wakingHosts[host.id] {
                        ProgressView(phase.rawValue).controlSize(.small)
                    } else {
                        Button("Wake Host", systemImage: "bolt") {
                            Task { await wake(host) }
                        }
                        .buttonStyle(.borderless)
                    }
                    if let wakeIssue = wakeProblems[host.id] {
                        Text(wakeIssue).font(.caption).foregroundStyle(.orange)
                    }
                }
                #if os(macOS)
                if MacServerMode.manages(host), serverMode.problem != nil {
                    Button("Retry Local Service", systemImage: "arrow.clockwise") {
                        Task { await serverMode.restore() }
                    }
                    .buttonStyle(.borderless)
                } else if state.needsKeychainAccess == true {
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
                    recoveryMenu("Restore Previous Sessions", sessions: interrupted, host: host, projects: projects)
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
        } else {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private func sessionRows(on host: TerminalHost, state: HostViewState) -> some View {
        let sessions = orderedSessions(on: host, state: state)
        if groupByProject && state.canGroupByProject {
            let groups = Dictionary(grouping: sessions, by: \.projectID)
            sessionRows(groups[nil, default: []], on: host, state: state)
            ForEach(orderedProjectIDs(in: state), id: \.self) { id in
                let group = ProjectGroup(hostID: host.id, projectID: id)
                DisclosureGroup(isExpanded: Binding(
                    get: { !collapsedProjects.contains(group) },
                    set: { expanded in
                        if expanded { collapsedProjects.remove(group) }
                        else { collapsedProjects.insert(group) }
                    }
                )) {
                    sessionRows(groups[id, default: []], on: host, state: state, inProjectGroup: true)
                } label: {
                    Label(state.projectName(for: id), systemImage: "folder")
                }
            }
        } else {
            sessionRows(sessions, on: host, state: state)
        }
    }

    private func sessionRows(_ sessions: [TerminalSession], on host: TerminalHost,
                             state: HostViewState, inProjectGroup: Bool = false) -> some View {
        let groupOrder = sessions.map(\.stableIdentity)
        return ForEach(sessions, id: \.stableIdentity) { target in
            sessionWithSubagents(target, on: host, state: state, inProjectGroup: inProjectGroup, groupOrder: groupOrder)
            #if os(macOS)
                .tag(SessionSelection(hostID: host.id, session: target))
                .selectionDisabled(!state.canAttach(to: target))
            #else
                .moveDisabled(sessions.count < 2)
            #endif
        }
        #if os(iOS)
        .onMove { offsets, destination in
            var moved = sessions
            moved.move(fromOffsets: offsets, toOffset: destination)
            saveSessionOrder(moved, on: host)
        }
        #endif
    }

    private func sessionWithSubagents(_ target: TerminalSession, on host: TerminalHost,
                                      state: HostViewState, inProjectGroup: Bool, groupOrder: [[String]]) -> some View {
        let key = SessionSelection(hostID: host.id, session: target)
        let activity = state.canAttach(to: target) && !target.isLogin ? target.agentActivity : nil
        let expanded = expandedSubagents.contains(key)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                sessionRow(target, on: host, state: state, inProjectGroup: inProjectGroup, groupOrder: groupOrder)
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
                    .padding(.leading, 27 + CGFloat(row.depth) * 14)
                    .padding(.trailing, 5)
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.agent.accessibilitySummary)
                }
            }
        }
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

    private func saveSessionOrder(_ moved: [TerminalSession], on host: TerminalHost) {
        guard let state = states[host.id] else { return }
        let all = orderedSessions(on: host, state: state)
        let available = Set(all.map(\.stableIdentity))
        let live = moved.filter { available.contains($0.stableIdentity) }
        updateSidebarOrder { $0.setSessions(live, within: all, on: host.id) }
    }

    private func moveDevices(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        var order = hosts.map(\.id)
        order.move(fromOffsets: offsets, toOffset: destination)
        updateSidebarOrder { $0.devices = order }
    }

    private func orderedProjectIDs(in state: HostViewState) -> [String] {
        Set(state.sessions.compactMap(\.projectID)).sorted {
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

    private func dropSession(_ source: TerminalSidebarSessionDrag, onto target: TerminalSession, on host: TerminalHost) {
        guard source.hostID == host.id, source.sessionID != target.stableIdentity,
              let state = states[host.id] else { return }
        var sessions = reorderableSessions(on: host, state: state, matching: target)
        guard let from = sessions.firstIndex(where: { $0.stableIdentity == source.sessionID }),
              let to = sessions.firstIndex(where: { $0.stableIdentity == target.stableIdentity }) else { return }
        sessions.move(fromOffsets: IndexSet(integer: from), toOffset: from < to ? to + 1 : to)
        saveSessionOrder(sessions, on: host)
    }

    private func reorderableSessions(on host: TerminalHost, state: HostViewState,
                                     matching target: TerminalSession) -> [TerminalSession] {
        let sessions = orderedSessions(on: host, state: state)
        if showingFavorites {
            let favorites = favoriteSessions
            return sessions.filter { favorites.contains(favoriteKey($0, on: host)) }
        }
        if groupByProject && state.canGroupByProject {
            return sessions.filter { $0.projectID == target.projectID }
        }
        return sessions
    }

    private func navigateSessions(_ offset: Int) {
        guard !adding, !showingServerMode, starting == nil, restartTarget == nil,
              renameTarget == nil, closeTarget == nil, showingStats == nil, editingAppearance == nil, editingWakeRelay == nil else { return }
        let favorites = favoriteSessions
        let targets = visibleHosts.flatMap { host -> [(TerminalHost, TerminalSession)] in
            guard !collapsed.contains(host.id), let state = states[host.id] else { return [] }
            var sessions = orderedSessions(on: host, state: state)
            if showingFavorites {
                sessions = sessions.filter { favorites.contains(favoriteKey($0, on: host)) }
            } else if groupByProject && state.canGroupByProject {
                let grouped = Dictionary(grouping: sessions, by: \.projectID)
                sessions = grouped[nil, default: []]
                for project in orderedProjectIDs(in: state)
                    where !collapsedProjects.contains(ProjectGroup(hostID: host.id, projectID: project)) {
                    sessions += grouped[project, default: []]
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

    private func sessionRow(_ target: TerminalSession, on host: TerminalHost,
                            state: HostViewState, inProjectGroup: Bool, groupOrder: [[String]]) -> some View {
        let projectName = inProjectGroup ? nil : target.projectID.map { state.projectName(for: $0) }
        let windows = target.windows == 1 ? "1 window" : "\(target.windows) windows"
        let subtitle = target.isNativeITerm ? "iTerm2 pane · Live preview" :
            projectName ?? "\(windows) · \(target.clients) attached"
        let activity = state.canAttach(to: target) && !target.isLogin ? target.agentActivity : nil
        #if os(macOS)
        let row = SessionSelection(hostID: host.id, session: target)
        let isSelected = selection == row
        let key = favoriteKey(target, on: host)
        let dragItem = TerminalSidebarSessionDrag(hostID: host.id, sessionID: target.stableIdentity)
        let dragSource = draggedSession?.hostID == host.id ? draggedSession?.sessionID : nil
        return HStack(spacing: 10) {
            if let name = activity?.name {
                TerminalAgentMark(name: name, size: 17).frame(width: 20)
            } else {
                Image(systemName: "terminal").foregroundStyle(Theme.accent).frame(width: 20)
            }
            Text(target.name).font(.body).lineLimit(1)
            Spacer(minLength: 4)
            if let activity {
                TerminalSidebarAgentStatus(activity: activity, selected: isSelected)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(target.name)
        .accessibilityValue(activity.map { [$0.name?.label, $0.state?.label ?? "Status not reported"]
        .compactMap { $0 }.joined(separator: " · ") } ?? "")
        .accessibilityIdentifier("terminal-session-\(target.name)")
        .padding(.leading, inProjectGroup ? 0 : 14)
        .padding(.vertical, 2)
        .contextMenu {
            sessionActions(target, host: host, state: state)
            Button(favoriteSessions.contains(key) ? "Remove from Favorites" : "Add to Favorites",
                   systemImage: "star") { toggleFavorite(key) }
        }
        .foregroundStyle(state.canAttach(to: target) ? .primary : .secondary)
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
        #else
        return NavigationLink(value: SessionSelection(hostID: host.id, session: target)) {
            HStack(spacing: 11) {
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
                    if let activity {
                        TerminalSidebarAgentStatus(activity: activity)
                    } else {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityValue(activity.map { [$0.name?.label, $0.state?.label ?? "Status not reported"]
            .compactMap { $0 }.joined(separator: " · ") } ?? "")
            .padding(.vertical, 4)
        }
        .accessibilityIdentifier("terminal-session-\(target.name)")
        .contextMenu { sessionActions(target, host: host, state: state) }
        .disabled(!state.canAttach(to: target))
        #endif
    }

    private func canRename(_ session: TerminalSession, in state: HostViewState) -> Bool {
        state.sessionRename == true && state.canAttach(to: session) && !session.isLogin
    }

    @ViewBuilder private func sessionActions(_ session: TerminalSession, host: TerminalHost, state: HostViewState) -> some View {
        if !session.isLogin {
            if state.sessionRename == nil || (session.job_id == nil && state.sessionClose == nil) {
                Text("Update Terminal on this host to manage sessions")
            } else if state.sessionRename == false || (session.job_id == nil && state.sessionClose == false) {
                Text("Some actions require permission from the host")
            }
            Button("Rename Session", systemImage: "pencil") {
                renameTarget = SessionTarget(host: host, session: session)
            }
            .disabled(!canRename(session, in: state))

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
            inventoryRevision[target.host.id, default: 0] += 1
            states[target.host.id]?.sessions.removeAll { $0.stableIdentity == target.session.stableIdentity }
            if selection == SessionSelection(hostID: target.host.id, session: target.session) { detachSelection() }
            saveInventory()
            await refresh([target.host])
        } catch {
            problem = error.localizedDescription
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

    private func wake(_ host: TerminalHost) async {
        guard let endpoint = host.wakeRelayURL, wakingHosts[host.id] == nil else { return }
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

    private func refresh(_ hosts: [TerminalHost]) async {
        await withTaskGroup(of: (UUID, Int, TerminalInventory?, String?, Bool).self) { tasks in
            for host in hosts {
                inventoryRevision[host.id, default: 0] += 1
                let revision = inventoryRevision[host.id, default: 0]
                #if os(macOS)
                if MacServerMode.manages(host) {
                    guard let profile = serverMode.profile, serverMode.problem == nil else {
                        states[host.id, default: HostViewState()].problem =
                            serverMode.problem ?? (serverMode.available ? "Starting local Terminal service…" : "The local Terminal service is missing.")
                        states[host.id]?.needsKeychainAccess = false
                        continue
                    }
                    HostCredential.registerManaged(profile.token, for: host.id)
                }
                #endif
                tasks.addTask {
                    do { return (host.id, revision, try await TerminalHTTP.inventory(on: host), nil, false) }
                    catch TerminalHostError.credentials(let status) {
                        return (host.id, revision, nil, TerminalHostError.credentials(status).localizedDescription,
                                status == errSecInteractionNotAllowed || status == errSecAuthFailed)
                    }
                    catch { return (host.id, revision, nil, error.localizedDescription, false) }
                }
            }
            for await (id, revision, inventory, error, needsKeychainAccess) in tasks {
                guard !Task.isCancelled else { return }
                guard inventoryRevision[id, default: 0] == revision else { continue }
                if let inventory {
                    applyInventory(inventory, hostID: id)
                    #if os(macOS)
                    if sessionLinkRequest == nil, let host = hosts.first(where: { $0.id == id }) {
                        openInitialSession(on: host, inventory: inventory)
                    }
                    #endif
                } else {
                    states[id, default: HostViewState()].problem = error
                    states[id]?.needsKeychainAccess = needsKeychainAccess
                }
            }
        }
        #if os(macOS)
        openNotificationTarget()
        #endif
        saveInventory()
    }

    private func applyInventory(_ inventory: TerminalInventory, hostID id: UUID) {
        let previous = states[id]
        #if os(macOS)
        if let host = hosts.first(where: { $0.id == id }) {
            // Only a previous successful refresh counts: cached or offline sessions carry no live status.
            let live = previous.flatMap { $0.problem == nil ? $0 : nil }
            TerminalNotifications.shared.inventoryChanged(
                on: host,
                previous: (live?.sessions ?? []).filter { live?.socketErrors[$0.socket] == nil },
                current: inventory.sessions, selected: selection)
        }
        #endif
        let retained = (previous?.sessions ?? []).filter { inventory.errors[$0.socket] != nil }
        let timestamp = Date.now
        deviceStats[id] = inventory.device_stats
        let responding = Set(inventory.online_sources ?? inventory.sessions.map(\.socket))
        let known = responding.union(inventory.errors.keys)
        var sourceLastSeen = (previous?.sourceLastSeen ?? [:]).filter { known.contains($0.key) }
        for source in responding { sourceLastSeen[source] = timestamp }
        states[id] = HostViewState(sessions: inventory.sessions + retained,
                                   socketErrors: inventory.errors,
                                   lastSeen: timestamp, projects: inventory.projects,
                                   recoverable: inventory.recoverable, sourceLastSeen: sourceLastSeen,
                                   reportedName: inventory.host_name ?? previous?.reportedName,
                                   loginTools: inventory.login_tools, folderBrowser: inventory.folder_browser,
                                   recentFolders: inventory.recent_folders, agents: inventory.agents,
                                   agentInstructions: inventory.agent_instructions, maySetupAgents: inventory.may_setup_agents,
                                   imageUploads: inventory.image_uploads, sessionRename: inventory.session_rename,
                                   sessionClose: inventory.session_close, sharedAppearance: inventory.appearance,
                                   mayEditAppearance: inventory.may_edit_appearance)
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

    private func restoreInventory() {
        guard let previous = try? JSONDecoder().decode([UUID: HostViewState].self, from: cachedInventory) else { return }
        for host in hosts where states[host.id] == nil {
            guard var state = previous[host.id] else { continue }
            state.problem = "Connecting to host…"
            states[host.id] = state
        }
    }

    private func saveInventory() {
        let previous = states.filter { $0.value.lastSeen != nil }
        if let encoded = try? JSONEncoder().encode(previous) { cachedInventory = encoded }
        #if os(iOS)
        let available = hosts.flatMap { host -> [TerminalScreenshotTarget] in
            guard let state = states[host.id], state.imageUploads == true else { return [] }
            return orderedSessions(on: host, state: state).compactMap { session in
                guard state.canAttach(to: session), !session.isLogin, session.job_id == nil else { return nil }
                return TerminalScreenshotTarget(hostID: host.id, session: session.stableIdentity,
                                                hostName: host.name, sessionName: session.name)
            }
        }
        do { try TerminalScreenshotInbox.publish(available) }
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
                        Group {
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
                        }.mobileTerminalRows()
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

private struct TerminalAgentMark: View {
    let name: TerminalAgentName
    let size: CGFloat

    private var style: (symbol: String, color: Color) {
        switch name {
        case .claude: ("asterisk", Color(red: 1, green: 0.63, blue: 0.46))
        case .codex: ("chevron.left.forwardslash.chevron.right", Color(red: 0.56, green: 0.83, blue: 1))
        case .gemini: ("sparkle", Color(red: 0.64, green: 0.67, blue: 1))
        case .opencode: ("square.dashed", Color(red: 0.68, green: 0.88, blue: 0.77))
        }
    }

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
    let requestInitialInput: Bool
    let resolveParent: (String) -> (name: String, open: () -> Void)?
    let taskLink: URL?
    let detach: () -> Void
    let renameSession: (() -> Void)?
    let showRestart: () -> Void
    @AppStorage(TerminalTextSize.preferenceKey) private var fontSize = TerminalTextSize.standard
    @AppStorage(TerminalCommandFolds.preferenceKey) private var collapseCommands = true
    @State private var commandFolds = TerminalCommandFolds()
    #if os(macOS)
    @AppStorage(TerminalSessionCommands.autoInputKey) private var autoInput = true
    #endif
    @State private var connection = TerminalConnection()
    @State private var attempt = 0
    @State private var recovery = TerminalAttachmentRecovery()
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

    private var showsChat: Bool { terminal.conversation == true && TerminalChatChoices.shared.showsChat(terminal) }

    @ViewBuilder private var chatSwitch: some View {
        if terminal.conversation == true {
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

    /// Types a chat message into the session and submits it, taking input first when this device
    /// does not have it. The same delivery as the iOS Compose sheet's "send and submit".
    private func sendChatMessage(_ text: String) async throws {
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
                throw TerminalHostError.detail("Couldn’t take input. Use Take Control, then send again.")
            }
        }
        #if os(iOS)
        try await sendMobileDraft(text, submit: true)
        #else
        let payload = try TerminalDraftPayload.make(
            text, submit: true, bracketed: !terminal.isNativeITerm && attachment.acceptsBracketedPaste?() == true)
        guard await attachment.sendDraft(payload) else { throw TerminalDraftError.delivery }
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            if uploadingImage {
                ProgressView("Adding image…").controlSize(.small).padding(8)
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
            if let problem = (connection.connected ? nil : availabilityIssue) ?? connection.problem {
                Text(problem).font(.callout).foregroundStyle(.orange).padding(8)
            }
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
                    #if os(iOS)
                    .accessibilityHidden(terminal.isNativeITerm || historyDrag != nil || showsChat)
                    .allowsHitTesting((historyDrag == nil || historyDrag?.isDragging == true) && !showsChat)
                    #else
                    .accessibilityHidden(terminal.isNativeITerm || showsChat)
                    .allowsHitTesting((!terminal.isNativeITerm || connection.youControl) && !showsChat)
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
            .overlay {
                if showsChat {
                    TerminalChatView(chat: TerminalChatStore.shared.chat(host: host, session: terminal),
                                     access: chatAccess, waitingForTerminal: chatWaitingForTerminal,
                                     agentWorking: chatAgentWorking,
                                     send: sendChatMessage) {
                        TerminalChatChoices.shared.set(false, for: terminal)
                    }
                }
            }
            #if os(iOS)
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
            #if os(macOS)
            terminalStatus
            #else
            if showsChat {
                EmptyView()
            } else if historyDrag == nil {
                MobileTerminalControls(input: mobileInput, canType: connection.youControl,
                                       hasDraft: !draft.wrappedValue.isEmpty) {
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
            if scenePhase == .active { await connection.verifyConnection() }
        }
        .task(id: ScreenshotDelivery(active: canReceiveSharedScreenshot, retry: screenshotRetry)) {
            if canReceiveSharedScreenshot { await deliverSharedScreenshots() }
        }
        #endif
        .task(id: Attachment(retry: attempt, hasViewport: connection.hasViewport)) {
            let current = connection
            guard current.hasViewport else { return }
            let initialInput = requestInitialInput && attempt == 0
            var requestInput = initialInput || wantsRestoredInput
            #if os(macOS)
            requestInput = requestInput || (autoInput && attempt == 0)
            #endif
            await current.run(host: host, target: terminal, requestInput: requestInput)
            guard !Task.isCancelled, connection === current else { return }
            recovery.ended(wasConnected: current.wasConnected, at: .now)
        }
        .onChange(of: lastConfirmedAt) { _, confirmed in
            if recovery.confirmSession(at: confirmed, reachable: reachable) { reconnect() }
        }
    }

    @ToolbarContentBuilder private var sessionToolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(terminal.name).font(.headline).lineLimit(1)
                Text("\(host.name) · \(inputStatus)")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("terminal-session-heading")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            chatSwitch
            if !connection.youControl { inputAction }
            sessionMenu
        }
        #else
        ToolbarItemGroup(placement: .primaryAction) {
            chatSwitch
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
            Button(connection.youControl ? "Release" : "Take Control",
                   systemImage: connection.youControl ? "eye" : "keyboard") {
                if connection.youControl { connection.releaseControl() } else { connection.takeControl() }
            }
            .accessibilityIdentifier("terminal-input-control")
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
            if let inputCapability { Text(inputCapability) }
            if reachable, !terminal.isLogin, let activity = terminal.agentActivity {
                Text(activity.state == nil ? activity.label + " · Status not reported" : activity.label)
            }
            Divider()
            #endif
            if let renameSession {
                Button("Rename Session", systemImage: "pencil", action: renameSession)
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
                        let markdown = "[Open Terminal session](<\(taskLink.absoluteString)>)"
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
                         chatShown: showsChat)
        #else
        TerminalRenderer(connection: connection, nativePaste: terminal.isNativeITerm ? pasteIntoNative : nil,
                         signIn: terminal.isLogin, fontSize: fontSize,
                         commandFolds: commandFolds, collapseCommands: canFoldCommands && collapseCommands,
                         mobileInput: mobileInput,
                         isShowingHistory: historyDrag?.isDragging == false,
                         onPinch: terminal.isNativeITerm ? nil : zoomText,
                         onHistoryDrag: connection.connected ? updateHistoryDrag : nil)
        #endif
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
            }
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
              let agent = terminal.agentActivity?.name, agent == .codex || agent == .claude else { return nil }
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

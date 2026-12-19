import SwiftUI
#if os(macOS)
import AppKit
#endif

struct TerminalProject: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let directory: String

    static let homeID = "@home"
    var defaultSessionName: String { id == Self.homeID ? "Shell" : name }
}

struct SessionDestination: Identifiable {
    let host: TerminalHost
    let projects: [TerminalProject]
    var loginTools: [TerminalLoginTool] = []
    var folderBrowser = false
    var recentFolders: [RecentSessionFolder] = []
    var agents: [TerminalAgentOption] = []
    var agentSetup: AgentSetupContext?
    /// The host lets this device start sessions in their own git worktree.
    var worktrees = false
    var worktreeRoot: String?

    var id: UUID { host.id }
}

struct TerminalAgentAccount: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    /// Whether this account reports activity to Terminal, and whether it links the host's global
    /// instructions. nil: not checked, or an older host.
    var hooks: Bool?
    var instructions: Bool?
    /// Whether Claude Code's status line records this account's usage limits for Terminal.
    var usage: Bool?
}

struct TerminalAgentOption: Codable, Hashable, Identifiable {
    let id: String
    let models: [String]
    let permissions: [String]
    let accounts: [TerminalAgentAccount]
    /// The name and feature flags the host reported for this agent; nil from an older host.
    var info: TerminalAgentInfo?

    var name: String { info?.label ?? TerminalAgentName(rawValue: id)?.label ?? id }
    var agentName: TerminalAgentName? { TerminalAgentName(rawValue: id) }

    /// The features to offer for this agent: the host's flags, else what this app has always offered for the agent.
    var capabilities: TerminalAgentCapabilities {
        info?.capabilities ?? agentName?.builtinCapabilities ?? .none
    }

    func merging(_ all: [String: TerminalAgentInfo]?) -> TerminalAgentOption {
        var copy = self
        copy.info = all?[id] ?? info
        return copy
    }
}

struct AgentLaunch: Codable, Equatable {
    var tool: String
    var model: String?
    var permissions: String?
    var account: String?
    /// Starts the agent as a member of a crew on a board (the crew skill); left out otherwise.
    var crew: CrewRole?
}

/// A crew member's place: master or slave, on one board (GITKITTIE-203).
struct CrewRole: Codable, Hashable {
    var role: String
    var board: String
    /// The rest of the crew, when Terminal names them to the agent (the Crews panel). Left out at New Session.
    var members: [CrewMemberRef]? = nil

    static let roles = ["master", "slave"]
    /// The agents the host can start with the crew skill.
    static let tools: Set<String> = ["claude", "codex"]
}

private func agentPermissionName(_ id: String) -> String {
    switch id {
    case "plan": "Plan Only"
    case "manual": "Ask Every Time"
    case "accept-edits": "Accept Edits"
    case "auto": "Auto"
    case "read-only": "Read Only"
    case "ask": "Ask When Needed"
    case "bypass": "Skip All Permissions"
    default: id
    }
}

struct RecoverableTerminalSession: Codable, Identifiable, Hashable {
    let id: String
    let project: String
    let name: String
    let directory: String?
    let interrupted_by_reboot: Bool?
    let last_used_at: TimeInterval?
    let resumes_codex: Bool?
    let resumes_claude: Bool?
    /// The git worktree this session ran in, while its folder still exists on the host. Older hosts send none.
    let worktree: RecoverableWorktree?
}

struct RecoverableWorktree: Codable, Hashable {
    let branch: String?
    let path: String
}

struct NewSessionDestinations: Identifiable {
    let choices: [SessionDestination]
    var preferredHost: UUID?
    var recovery: RecoverableTerminalSession?
    var signIn = false
    /// An agent choice to start from instead of the last one used on the host ("New Claude Work session" in the palette).
    var preset: AgentLaunch?
    let id = UUID()
}

enum TerminalLoginTool: String, CaseIterable, Identifiable {
    case claude, codex, gh

    var id: String { rawValue }
    var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .gh: "GitHub CLI"
        }
    }
}

struct NewSessionRequest: Encodable, Equatable {
    var request_id = UUID()
    let project: String
    let title: String
    var replaces: String?
    var login: String?
    var directory: String?
    var agent: AgentLaunch?
    var worktree: WorktreeRequest?
}

struct WorktreeRequest: Encodable, Equatable {
    let branch: String
}

private struct WorktreePlanKey: Equatable {
    let host: TerminalHost
    let project: String
    let directory: String
    let branch: String
}

struct NewSessionResult: Decodable {
    let session: TerminalSession?
    let message: String?
}

private struct FolderSessionMatch: Decodable {
    let session: TerminalSession
    let created_at: TimeInterval
}

private struct PlanTaskID: Equatable {
    let key: WorktreePlanKey?
    let worktree: Bool
}

private struct FolderSessionSearch: Equatable {
    let host: TerminalHost
    let project: String
    let directory: String
}

struct NewTerminalSession: View {
    @Environment(\.dismiss) private var dismiss
    let destinations: [SessionDestination]
    let recovery: RecoverableTerminalSession?
    let signIn: Bool
    let openExisting: (TerminalHost, TerminalSession) -> Void
    let didCreate: (TerminalHost, TerminalSession) -> Void

    @State private var selectedHost: UUID
    @State private var selectedProject: String
    @State private var loginTool: TerminalLoginTool?
    @State private var directory = ""
    @State private var browseFolders = false
    @State private var choice = AgentChoice()
    /// A folder picked together with a project change, so `onChange(of: selectedProject)` keeps it.
    @State private var pendingDirectory: String?
    @State private var matches: [FolderSessionMatch] = []
    @State private var matchedFolder: FolderSessionSearch?
    @State private var name = ""
    @State private var issue: String?
    @State private var working = false
    @State private var lastRequest: NewSessionRequest?
    @State private var lastHost: UUID?
    @State private var showingAgentSetup = false
    @State private var useWorktree = false
    @State private var branchName = ""
    @State private var branchEdited = false
    @State private var plan: WorktreePlan?
    @State private var planned: WorktreePlanKey?
    /// Agents refreshed by Agent Setup while this sheet is open; the destinations were captured earlier.
    @State private var refreshedAgents: [UUID: [TerminalAgentOption]] = [:]
    /// What each host reported about its accounts' limits, read when the sheet opens or the host changes.
    @State private var limitReadings: [UUID: [TerminalUsageAccount]] = [:]

    init(destinations: [SessionDestination], preferredHost: UUID? = nil, recovery: RecoverableTerminalSession? = nil, signIn: Bool = false,
         preset: AgentLaunch? = nil,
         openExisting: @escaping (TerminalHost, TerminalSession) -> Void,
         didCreate: @escaping (TerminalHost, TerminalSession) -> Void) {
        self.destinations = destinations
        self.recovery = recovery
        self.signIn = signIn
        self.openExisting = openExisting
        self.didCreate = didCreate
        #if os(macOS)
        let defaultDestination = destinations.first { $0.host.isLocal } ?? destinations[0]
        #else
        let defaultDestination = destinations[0]
        #endif
        let initialDestination = destinations.first { $0.id == preferredHost } ?? defaultDestination
        let plain = !signIn && recovery == nil
        let remembered = plain ? Self.rememberedStart(in: initialDestination) : nil
        let initialProject = signIn ? TerminalProject.homeID
            : recovery?.project ?? remembered?.project ?? initialDestination.projects[0].id
        _selectedHost = State(initialValue: initialDestination.id)
        _selectedProject = State(initialValue: initialProject)
        _loginTool = State(initialValue: signIn ? initialDestination.loginTools.first : nil)
        _directory = State(initialValue: recovery?.directory ?? remembered?.directory ?? initialDestination.projects.first {
            $0.id == initialProject
        }?.directory ?? "")
        if plain {
            _choice = State(initialValue: preset.map { AgentChoice(applying: $0, on: initialDestination) }
                ?? AgentChoice(restoring: initialDestination))
        }
    }

    private static func isUsable(_ folder: RecentSessionFolder, on host: TerminalHost) -> Bool {
        #if os(macOS)
        if host.isLocal {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: folder.directory, isDirectory: &isFolder) && isFolder.boolValue
        }
        #endif
        return true
    }

    /// Remembered folders of this host whose project the host still offers, most recent first.
    private static func recentFolders(in destination: SessionDestination) -> [RecentSessionFolder] {
        guard destination.folderBrowser else { return [] }
        var seen: Set<RecentSessionFolder> = []
        let folders = NewSessionMemory.folders(host: destination.id) + destination.recentFolders
        return Array(folders.filter { folder in
            seen.insert(folder).inserted && isUsable(folder, on: destination.host)
                && destination.projects.contains { $0.id == folder.project }
        }.prefix(NewSessionMemory.limit))
    }

    private static func rememberedStart(in destination: SessionDestination, project: String? = nil) -> RecentSessionFolder? {
        recentFolders(in: destination).first {
            project == nil || $0.project == project
        }
    }

    private var plainSession: Bool { !signIn && recovery == nil }
    private var recentFolders: [RecentSessionFolder] {
        guard plainSession, let destination else { return [] }
        return Self.recentFolders(in: destination)
    }
    private var selectedAgent: TerminalAgentOption? {
        guard plainSession, let tool = choice.tool else { return nil }
        return destination?.agents.first { $0.id == tool }
    }

    private var inRepository: Bool { plainSession && destination?.worktrees == true && plan?.repo == true }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMdd-HHmm"
        return formatter
    }()

    private var branchSlug: String {
        let source = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.isEmpty { return Self.stamp.string(from: Date()) }
        let folded = source.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        let slug = folded.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
        let parts = slug.split(separator: "-", omittingEmptySubsequences: true)
        return String(parts.joined(separator: "-").prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private var defaultBranch: String { "feat/\(branchSlug)" }

    private var effectiveBranch: String {
        let typed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        return branchEdited && !typed.isEmpty ? typed : defaultBranch
    }

    private var branchBinding: Binding<String> {
        Binding(get: { branchEdited ? branchName : defaultBranch }, set: { branchName = $0; branchEdited = !$0.isEmpty })
    }

    private var planKey: WorktreePlanKey? {
        guard plainSession, let destination, destination.worktrees, let project, directory.hasPrefix("/") else { return nil }
        return WorktreePlanKey(host: destination.host, project: project.id, directory: directory, branch: useWorktree ? effectiveBranch : "")
    }

    private var worktreeBlocked: Bool {
        useWorktree && inRepository && (plan?.error != nil || planned != planKey)
    }

    @ViewBuilder private var worktreeSection: some View {
        if inRepository, let plan {
            Section("Worktree") {
                Toggle("Own worktree", isOn: $useWorktree)
                    .accessibilityIdentifier("new-session-worktree")
                if useWorktree {
                    TextField("Branch", text: branchBinding)
                        .font(.body.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .accessibilityIdentifier("new-session-branch")
                    LabeledContent("Based on", value: plan.base_label ?? "HEAD")
                    if planned == planKey, let path = plan.path {
                        LabeledContent("Folder") { Text(path).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                    if planned == planKey, let error = plan.error {
                        Text(error).foregroundStyle(.orange)
                    } else {
                        Text("The agent starts in a new git worktree on a new branch from \(plan.base_label ?? "the current commit") of \(plan.repo_name ?? "the repository"), fetched first when it has a remote. Your checkout is not touched.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func loadPlan(_ key: WorktreePlanKey?) async {
        guard let key else { plan = nil; planned = nil; return }
        do {
            try await Task.sleep(for: .milliseconds(300))
            let found = try await TerminalHTTP.worktreePlan(on: key.host, project: key.project, path: key.directory,
                                                            branch: key.branch)
            if !Task.isCancelled { plan = found; planned = key }
        } catch is CancellationError {
        } catch {
            // The option is simply not offered for a host that cannot say, including an older host.
            if !Task.isCancelled { plan = nil; planned = nil }
        }
    }

    private func select(project id: String, directory path: String) {
        if selectedProject != id {
            pendingDirectory = path
            selectedProject = id
        }
        directory = path
    }

    private func choose(project id: String, directory path: String, on host: TerminalHost) {
        select(project: id, directory: path)
        NewSessionMemory.record(RecentSessionFolder(project: id, directory: path), host: host.id)
        issue = nil
    }

    private func recentLabel(_ folder: RecentSessionFolder) -> String {
        #if os(macOS)
        if destination?.host.isLocal == true { return (folder.directory as NSString).abbreviatingWithTildeInPath }
        #endif
        return folder.directory
    }

    private var agentBinding: Binding<String> {
        Binding(get: { choice.tool ?? "" }, set: { id in
            var next = choice
            if next.tool != id { next.dropCustomModel() }
            next.tool = id.isEmpty ? nil : id
            next.normalise(for: destination?.agents.first { $0.id == id })
            choice = next
        })
    }

    #if os(macOS)
    private func chooseLocalFolder() {
        guard let destination, let project else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = URL(fileURLWithPath: directory.isEmpty ? NSHomeDirectory() : directory, isDirectory: true)
        let apply: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url, selectedHost == destination.id else { return }
            choose(project: project.id, directory: url.path, on: destination.host)
        }
        if let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil {
            panel.beginSheetModal(for: window, completionHandler: apply)
        } else {
            panel.begin(completionHandler: apply)
        }
    }
    #endif

    private var destination: SessionDestination? {
        guard var found = destinations.first(where: { $0.id == selectedHost }) else { return nil }
        if let refreshed = refreshedAgents[found.id] { found.agents = refreshed }
        return found
    }
    private var project: TerminalProject? { destination?.projects.first { $0.id == selectedProject } }

    private var title: String {
        if signIn { return "Sign In" }
        if recovery?.resumes_codex == true { return "Resume Codex Session" }
        if recovery?.resumes_claude == true { return "Resume Claude Code Session" }
        if recovery?.interrupted_by_reboot == true { return "Restore Session" }
        return recovery == nil ? "New Session" : "Start a Fresh Shell"
    }

    private var folderSearch: FolderSessionSearch? {
        guard !signIn, recovery == nil, let destination, let project,
              directory.hasPrefix("/") else { return nil }
        return FolderSessionSearch(host: destination.host, project: project.id, directory: directory)
    }

    private var startLabel: LocalizedStringKey {
        if signIn { return "Sign In" }
        if recovery?.resumes_codex == true { return "Resume Codex" }
        if recovery?.resumes_claude == true { return "Resume Claude Code" }
        if recovery?.interrupted_by_reboot == true { return "Restore" }
        return recovery == nil ? "Start New" : "Start"
    }

    private var startButton: some View {
        Button(startLabel, action: start)
            .disabled(working || project == nil || (signIn ? loginTool == nil : directory.isEmpty) || worktreeBlocked
                      || (!signIn && choice.crewIncomplete))
    }

    @ViewBuilder private var folderSelector: some View {
        #if os(macOS)
        if destination?.host.isLocal == true {
            Text(directory).textSelection(.enabled).font(.callout.monospaced())
            Button("Choose Folder…", systemImage: "folder", action: chooseLocalFolder)
                .disabled(project == nil)
        } else {
            hostFolderSelector
        }
        #else
        hostFolderSelector
        #endif
    }

    private var hostFolderSelector: some View {
        Group {
            TextField("Path on host", text: $directory, prompt: Text("/absolute/folder/path"))
                .font(.body.monospaced())
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
                .accessibilityIdentifier("new-session-directory")
            Button("Browse Folders", systemImage: "folder") { browseFolders = true }
                .disabled(project == nil)
        }
    }

    /// The chosen account has used up a limit: say so, and offer the fallback in one tap.
    @ViewBuilder private func limitWarning(_ agent: TerminalAgentOption) -> some View {
        if !choice.account.isEmpty,
           let warning = TerminalLimitSuggestion.warning(for: choice.account, agent: agent.id,
                                                         in: limitReadings[selectedHost] ?? []) {
            Label(warning.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            if let id = warning.useAccount {
                Button("Use \(warning.useTitle ?? id)") { choice.account = id }
                    .accessibilityIdentifier("use-fallback-account")
            }
        }
    }

    /// Without readings (an older host, or one that cannot be reached) there is simply no warning.
    private func readLimits() async {
        guard plainSession, let host = destination?.host else { return }
        if let found = try? await TerminalHTTP.agentUsage(on: host) { limitReadings[host.id] = found }
    }

    private func agentSection(_ agents: [TerminalAgentOption]) -> some View {
        Section("Agent") {
            Picker("Agent", selection: agentBinding) {
                Text("None").tag("")
                ForEach(agents) { agent in
                    if let mark = agent.agentName {
                        Label(agent.name, systemImage: TerminalAgentMark.symbol(mark)).tag(agent.id)
                    } else {
                        Text(agent.name).tag(agent.id)
                    }
                }
            }
            if let agent = selectedAgent {
                HStack(spacing: 8) {
                    if let mark = agent.agentName { TerminalAgentMark(name: mark, size: 14) }
                    Text(agent.capabilities.mode || agent.capabilities.chat
                         ? agent.name : "\(agent.name) runs in the terminal. Terminal shows its screen; mode, Chat and limits are not available for it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Model", selection: $choice.model) {
                    Text("Default").tag("")
                    ForEach(agent.models, id: \.self) { Text($0).tag($0) }
                    Text("Custom…").tag(AgentChoice.customModelTag)
                }
                if choice.model == AgentChoice.customModelTag {
                    TextField("Model name", text: $choice.customModel)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                }
                Picker("Permissions", selection: $choice.permission) {
                    Text("Default").tag("")
                    ForEach(agent.permissions, id: \.self) { Text(agentPermissionName($0)).tag($0) }
                }
                if choice.permission == "bypass" {
                    Text("The agent runs commands and edits files without asking.").foregroundStyle(.secondary)
                }
                if agent.accounts.count > 1 {
                    Picker("Account", selection: $choice.account) {
                        Text("Automatic").tag("")
                        ForEach(agent.accounts) { Text($0.name).tag($0.id) }
                    }
                    if choice.account.isEmpty {
                        Text("Uses the account your shell picks for this folder.").foregroundStyle(.secondary)
                    }
                    limitWarning(agent)
                }
                if CrewRole.tools.contains(agent.id) {
                    Picker("Crew Role", selection: $choice.crewRole) {
                        Text("None").tag("")
                        Text("Master").tag("master")
                        Text("Slave").tag("slave")
                    }
                    if !choice.crewRole.isEmpty {
                        TextField("Board", text: $choice.crewBoard, prompt: Text("Bronto Bay"))
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        Text(choice.crewRole == "master"
                             ? "Starts as the crew’s master: it hands cards on this board to its slaves and merges their pull requests once CI is green."
                             : "Starts as a slave: it works only the cards on this board assigned to it and hands each back as a pull request.")
                            .foregroundStyle(.secondary)
                    }
                }
                if agent.missingActivityReports(account: choice.account) {
                    Text("Terminal can’t show this agent’s activity or subagents on this host yet.")
                        .foregroundStyle(.orange)
                    Button("Agent Setup…") { showingAgentSetup = true }
                }
            }
        }
    }

    private var fields: some View {
        Form {
            if let recovery {
                LabeledContent("Session", value: recovery.name)
                if let destination { LabeledContent("Host", value: destination.host.name) }
                if let project { LabeledContent("Location", value: project.name) }
                Group {
                    if recovery.resumes_codex == true {
                        Text("Resume the saved Codex conversation in its original starting folder.")
                    } else if recovery.resumes_claude == true {
                        Text("Resume the saved Claude Code conversation in its original starting folder.")
                    } else if recovery.interrupted_by_reboot == true {
                        Text("The Mac restarted. Restore this session’s name and starting folder in a fresh shell.")
                    } else {
                        Text("The previous process ended. Start a fresh shell in this location.")
                    }
                }
                .foregroundStyle(.secondary)
            } else {
                Picker("Host", selection: $selectedHost) {
                    ForEach(destinations) { destination in
                        Text(destination.host.name).tag(destination.id)
                    }
                }
                if signIn {
                    Picker("Tool", selection: $loginTool) {
                        ForEach(destination?.loginTools ?? []) { tool in
                            Text(tool.name).tag(Optional(tool))
                        }
                    }
                    Text("The tool saves your sign-in on this host so you can use it from any paired device.")
                        .foregroundStyle(.secondary)
                } else if (destination?.projects.count ?? 0) > 1 {
                    Picker("Project", selection: $selectedProject) {
                        ForEach(destination?.projects ?? []) { project in
                            Text(project.name).tag(project.id)
                        }
                    }
                }
            }
            if !signIn {
                Section("Starting Folder") {
                    if destination?.folderBrowser == true && recovery == nil {
                        folderSelector
                    } else {
                        Text(directory).textSelection(.enabled).font(.callout.monospaced())
                    }
                    if !recentFolders.isEmpty {
                        Menu("Recent Folders", systemImage: "clock") {
                            if let destination {
                                ForEach(recentFolders, id: \.self) { folder in
                                    Button(recentLabel(folder)) {
                                        choose(project: folder.project, directory: folder.directory, on: destination.host)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if plainSession, let agents = destination?.agents, !agents.isEmpty {
                agentSection(agents)
            }
            worktreeSection
            if let destination, matchedFolder == folderSearch, !matches.isEmpty {
                Section("Open an Existing Session") {
                    ForEach(matches, id: \.session.stableIdentity) { match in
                        Button {
                            if let project { choose(project: project.id, directory: directory, on: destination.host) }
                            openExisting(destination.host, match.session)
                            dismiss()
                        } label: {
                            LabeledContent {
                                Text(Date(timeIntervalSince1970: match.created_at), style: .relative)
                            } label: {
                                Label(match.session.name, systemImage: "terminal")
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if recovery == nil && !signIn {
                Section("Session") {
                    TextField("Name", text: $name, prompt: Text(project?.defaultSessionName ?? "Shell"))
                        .accessibilityIdentifier("new-session-name")
                        .onSubmit(start)
                }
            }
            if working { ProgressView(signIn ? "Starting sign-in…" : "Starting shell…") }
            if let issue { Text(issue).foregroundStyle(.orange) }
        }
        .formStyle(.grouped)
        .disabled(working)
    }

    var body: some View {
        #if os(macOS)
        let panel = TerminalPanel(title: title) {
            fields.scrollContentBackground(.hidden)
        } actions: {
            Button("Cancel") { dismiss() }.disabled(working).keyboardShortcut(.cancelAction)
            startButton.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        #else
        let panel = NavigationStack {
            fields.mobileTerminalForm().navigationTitle(title).toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
                ToolbarItem(placement: .confirmationAction) { startButton }
            }
        }
        #endif
        panel
        .onChange(of: selectedHost) { _, _ in
            loginTool = signIn ? destination?.loginTools.first : nil
            if signIn {
                selectedProject = TerminalProject.homeID
                directory = project?.directory ?? ""
            } else if let destination {
                let first = destination.projects.first
                let start = recovery == nil ? Self.rememberedStart(in: destination) : nil
                select(project: start?.project ?? first?.id ?? "", directory: start?.directory ?? first?.directory ?? "")
                if recovery == nil { choice = AgentChoice(restoring: destination) }
            }
        }
        .onChange(of: selectedProject) { _, _ in
            if let pendingDirectory {
                directory = pendingDirectory
                self.pendingDirectory = nil
            } else if plainSession, let destination, let start = Self.rememberedStart(in: destination, project: selectedProject) {
                directory = start.directory
            } else {
                directory = project?.directory ?? ""
            }
        }
        .onChange(of: plan?.repo) { _, repo in if repo != true { useWorktree = false } }
        .sheet(isPresented: $browseFolders) {
            if let destination, let project {
                TerminalFolderPicker(host: destination.host, project: project, startPath: directory) {
                    choose(project: project.id, directory: $0, on: destination.host)
                }
            }
        }
        .sheet(isPresented: $showingAgentSetup) {
            if let destination, let setup = destination.agentSetup {
                AgentSetupView(host: destination.host, agents: destination.agents, context: setup) { agents in
                    refreshedAgents[destination.id] = agents
                }
            }
        }
        .task(id: folderSearch) { await findSessions(in: folderSearch) }
        .task(id: selectedHost) { await readLimits() }
        .task(id: PlanTaskID(key: planKey, worktree: useWorktree)) { await loadPlan(planKey) }
        .interactiveDismissDisabled(working)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: signIn ? 300 : 385)
        #endif
    }

    private func findSessions(in search: FolderSessionSearch?) async {
        matches = []
        guard let search, var url = URLComponents(url: search.host.endpoint("session-matches"),
                                                  resolvingAgainstBaseURL: false) else { return }
        url.queryItems = [URLQueryItem(name: "project", value: search.project), URLQueryItem(name: "path", value: search.directory)]
        guard let endpoint = url.url else { return }
        do {
            try await Task.sleep(for: .milliseconds(300))
            let request = try TerminalHTTP.request(endpoint, hostID: search.host.id)
            let found: [FolderSessionMatch] = try await TerminalHTTP.fetch(request, on: search.host)
            if !Task.isCancelled, folderSearch == search {
                matchedFolder = search
                matches = found
            }
        } catch {
            // Folder suggestions are optional, including on older hosts.
        }
    }

    private func start() {
        guard !working, let destination, let project else { return }
        let host = destination.host
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = loginTool.map { "\($0.name) Sign-in" }
            ?? recovery?.name ?? (trimmed.isEmpty ? project.defaultSessionName : trimmed)
        let startingFolder = !signIn && recovery == nil && directory != project.directory ? directory : nil
        let agent = plainSession ? choice.launch(for: selectedAgent) : nil
        let worktree = useWorktree && inRepository ? WorktreeRequest(branch: effectiveBranch) : nil
        var payload = NewSessionRequest(project: project.id, title: title, replaces: recovery?.id,
                                        login: loginTool?.rawValue, directory: startingFolder, agent: agent,
                                        worktree: worktree)
        if lastHost == host.id, let lastRequest, lastRequest.title == title, lastRequest.project == project.id,
           lastRequest.login == payload.login, lastRequest.directory == payload.directory,
           lastRequest.agent == payload.agent, lastRequest.worktree == payload.worktree {
            payload = lastRequest
        }
        lastHost = host.id
        lastRequest = payload
        working = true
        issue = nil
        Task {
            defer { working = false }
            do {
                var request = try TerminalHTTP.request(host.endpoint("sessions"), hostID: host.id)
                request.httpMethod = "POST"
                request.httpBody = try JSONEncoder().encode(payload)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let outcome: NewSessionResult = try await TerminalHTTP.fetch(request, on: host)
                guard let session = outcome.session else {
                    lastRequest = nil
                    throw TerminalHostError.detail(outcome.message ?? "The host could not start the session.")
                }
                if plainSession {
                    NewSessionMemory.record(RecentSessionFolder(project: project.id, directory: directory), host: host.id)
                    NewSessionMemory.setAgent(agent, host: host.id)
                }
                didCreate(host, session)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

/// The Agent section's state. Every value is checked against the agent actually selected, so a
/// model, permission or account the agent does not offer can never be sent.
private struct AgentChoice: Equatable {
    static let customModelTag = "\u{1}custom-model"

    var tool: String?
    var model = ""
    var customModel = ""
    var permission = ""
    var account = ""
    var crewRole = ""
    var crewBoard = ""

    init() {}

    /// A crew role was chosen but its board is still empty: nothing can start yet.
    var crewIncomplete: Bool {
        !crewRole.isEmpty && crewBoard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The last choice made on this host, when the host still offers that agent.
    init(restoring destination: SessionDestination) {
        if let launch = NewSessionMemory.agent(host: destination.id) {
            self.init(applying: launch, on: destination)
        } else {
            self.init()
        }
    }

    /// A given choice, when the host still offers that agent.
    init(applying launch: AgentLaunch, on destination: SessionDestination) {
        self.init()
        guard let option = destination.agents.first(where: { $0.id == launch.tool }) else { return }
        tool = option.id
        if let remembered = launch.model {
            if option.models.contains(remembered) {
                model = remembered
            } else {
                model = Self.customModelTag
                customModel = remembered
            }
        }
        permission = launch.permissions ?? ""
        account = launch.account ?? ""
        crewRole = launch.crew?.role ?? ""
        crewBoard = launch.crew?.board ?? ""
        normalise(for: option)
    }

    mutating func dropCustomModel() {
        if model == Self.customModelTag { model = "" }
        customModel = ""
    }

    mutating func normalise(for option: TerminalAgentOption?) {
        guard let option else { self = AgentChoice(); return }
        if !model.isEmpty, model != Self.customModelTag, !option.models.contains(model) { model = "" }
        if !permission.isEmpty, !option.permissions.contains(permission) { permission = "" }
        if !account.isEmpty, !option.accounts.contains(where: { $0.id == account }) { account = "" }
        if !CrewRole.tools.contains(option.id) || !CrewRole.roles.contains(crewRole) { crewRole = "" }
    }

    func launch(for option: TerminalAgentOption?) -> AgentLaunch? {
        guard let option, tool == option.id else { return nil }
        let custom = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = model == Self.customModelTag ? custom : model
        return AgentLaunch(tool: option.id,
                           model: chosenModel.isEmpty ? nil : chosenModel,
                           permissions: permission.isEmpty ? nil : permission,
                           account: option.accounts.count > 1 && !account.isEmpty ? account : nil,
                           crew: crewLaunch(for: option))
    }

    private func crewLaunch(for option: TerminalAgentOption) -> CrewRole? {
        let board = crewBoard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CrewRole.tools.contains(option.id), CrewRole.roles.contains(crewRole), !board.isEmpty else { return nil }
        return CrewRole(role: crewRole, board: board)
    }
}

private struct TerminalFolderListing: Decodable {
    let path: String
    let parent: String?
    let folders: [String]
    let truncated: Bool
}

private struct TerminalFolderPicker: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let project: TerminalProject
    let startPath: String
    let choose: (String) -> Void
    @State private var path: String?
    @State private var listing: TerminalFolderListing?
    @State private var issue: String?
    @State private var loading = true

    var body: some View {
        TerminalSheet(title: "Choose a Folder") {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Button("Parent Folder", systemImage: "arrow.up") {
                        if let parent = listing?.parent { path = parent }
                    }
                    .labelStyle(.iconOnly)
                    .disabled(loading || listing?.parent == nil)
                    Text(listing?.path ?? path ?? startPath)
                        .font(.callout.monospaced())
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                .padding()
                Divider()
                if loading {
                    ProgressView("Loading folders…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let issue {
                    VStack(spacing: 12) {
                        Text(issue)
                        Button("Go to \(project.name)") { path = project.directory }
                            .disabled((path ?? startPath) == project.directory)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let listing {
                    if listing.folders.isEmpty {
                        ContentUnavailableView("No Subfolders", systemImage: "folder")
                    } else {
                        List {
                            ForEach(listing.folders, id: \.self) { name in
                                Button {
                                    path = (listing.path as NSString).appendingPathComponent(name)
                                } label: {
                                    HStack {
                                        Label(name, systemImage: "folder")
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            if listing.truncated {
                                Text("Showing the first 500 folders. You can enter a path directly in New Session.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } secondary: {
            Button("Cancel") { dismiss() }
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
        } primary: {
            Button("Use This Folder") {
                guard let listing else { return }
                choose(listing.path)
                dismiss()
            }
            .disabled(loading || listing == nil)
            #if os(macOS)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            #endif
        }
        .task(id: path) { await load(path ?? (startPath.isEmpty ? project.directory : startPath)) }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 380)
        #endif
    }

    private func load(_ selected: String) async {
        loading = true
        listing = nil
        issue = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let endpoint = host.endpoint("session-directories")
            guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
                throw TerminalHostError.invalidAddress
            }
            parts.queryItems = [URLQueryItem(name: "project", value: project.id), URLQueryItem(name: "path", value: selected)]
            guard let url = parts.url else { throw TerminalHostError.invalidAddress }
            let request = try TerminalHTTP.request(url, hostID: host.id)
            let result: TerminalFolderListing = try await TerminalHTTP.fetch(request, on: host)
            if !Task.isCancelled { listing = result }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

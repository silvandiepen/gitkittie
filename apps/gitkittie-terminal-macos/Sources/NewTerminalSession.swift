import SwiftUI
#if os(macOS)
import UniformTypeIdentifiers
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

    var id: UUID { host.id }
}

struct RecoverableTerminalSession: Codable, Identifiable, Hashable {
    let id: String
    let project: String
    let name: String
    let directory: String?
}

struct NewSessionDestinations: Identifiable {
    let choices: [SessionDestination]
    var recovery: RecoverableTerminalSession?
    var signIn = false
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

private struct NewSessionRequest: Encodable, Equatable {
    var request_id = UUID()
    let project: String
    let title: String
    var replaces: String?
    var login: String?
    var directory: String?
}

private struct NewSessionResult: Decodable {
    let session: TerminalSession?
    let message: String?
}

struct NewTerminalSession: View {
    @Environment(\.dismiss) private var dismiss
    let destinations: [SessionDestination]
    let recovery: RecoverableTerminalSession?
    let signIn: Bool
    let didCreate: (TerminalHost, TerminalSession) -> Void

    @State private var selectedHost: UUID
    @State private var selectedProject: String
    @State private var loginTool: TerminalLoginTool?
    @State private var directory = ""
    @State private var browseFolders = false
    #if os(macOS)
    @State private var chooseLocalFolder = false
    #endif
    @State private var name = ""
    @State private var issue: String?
    @State private var working = false
    @State private var lastRequest: NewSessionRequest?
    @State private var lastHost: UUID?

    init(destinations: [SessionDestination], recovery: RecoverableTerminalSession? = nil, signIn: Bool = false,
         didCreate: @escaping (TerminalHost, TerminalSession) -> Void) {
        self.destinations = destinations
        self.recovery = recovery
        self.signIn = signIn
        self.didCreate = didCreate
        _selectedHost = State(initialValue: destinations[0].id)
        _selectedProject = State(initialValue: signIn ? TerminalProject.homeID : recovery?.project ?? destinations[0].projects[0].id)
        _loginTool = State(initialValue: signIn ? destinations[0].loginTools.first : nil)
        _directory = State(initialValue: recovery?.directory ?? destinations[0].projects.first {
            $0.id == (recovery?.project ?? destinations[0].projects[0].id)
        }?.directory ?? "")
    }

    private var destination: SessionDestination? { destinations.first { $0.id == selectedHost } }
    private var project: TerminalProject? { destination?.projects.first { $0.id == selectedProject } }

    private var title: String { signIn ? "Sign In" : recovery == nil ? "New Session" : "Start a Fresh Shell" }

    private var startButton: some View {
        Button(signIn ? "Sign In" : "Start", action: start)
            .disabled(working || project == nil || (signIn ? loginTool == nil : directory.isEmpty))
    }

    @ViewBuilder private var folderSelector: some View {
        #if os(macOS)
        if destination?.host.isLocal == true {
            Text(directory).textSelection(.enabled).font(.callout.monospaced())
            Button("Choose Folder…", systemImage: "folder") { chooseLocalFolder = true }
                .disabled(project == nil)
                .fileImporter(isPresented: $chooseLocalFolder, allowedContentTypes: [.folder]) { result in
                    do {
                        directory = try result.get().path
                        issue = nil
                    } catch {
                        issue = error.localizedDescription
                    }
                }
                .fileDialogDefaultDirectory(URL(fileURLWithPath: directory, isDirectory: true))
                .fileDialogConfirmationLabel("Choose")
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

    private var fields: some View {
        Form {
            if let recovery {
                LabeledContent("Session", value: recovery.name)
                if let destination { LabeledContent("Host", value: destination.host.name) }
                if let project { LabeledContent("Location", value: project.name) }
                Text("The previous process ended. Start a fresh shell in this location.")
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
            selectedProject = signIn ? TerminalProject.homeID : destination?.projects.first?.id ?? ""
            loginTool = signIn ? destination?.loginTools.first : nil
            directory = project?.directory ?? ""
        }
        .onChange(of: selectedProject) { _, _ in directory = project?.directory ?? "" }
        .sheet(isPresented: $browseFolders) {
            if let destination, let project {
                TerminalFolderPicker(host: destination.host, project: project, startPath: directory) {
                    directory = $0
                }
            }
        }
        .interactiveDismissDisabled(working)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: signIn ? 300 : 385)
        #endif
    }

    private func start() {
        guard !working, let destination, let project else { return }
        let host = destination.host
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = loginTool.map { "\($0.name) Sign-in" }
            ?? recovery?.name ?? (trimmed.isEmpty ? project.defaultSessionName : trimmed)
        let startingFolder = !signIn && recovery == nil && directory != project.directory ? directory : nil
        var payload = NewSessionRequest(project: project.id, title: title, replaces: recovery?.id,
                                        login: loginTool?.rawValue, directory: startingFolder)
        if lastHost == host.id, let lastRequest, lastRequest.title == title, lastRequest.project == project.id,
           lastRequest.login == payload.login, lastRequest.directory == payload.directory {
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
                didCreate(host, session)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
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

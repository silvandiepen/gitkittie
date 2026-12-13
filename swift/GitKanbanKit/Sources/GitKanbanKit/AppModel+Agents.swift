import Foundation
import GitKittieKit
import GitPontCore
import TasksAgentTools

// Agent access: a local MCP server (`MCPServer.swift`) through which an agent reads and
// changes the boards in the app's sidebar, without having their repository on disk. The
// app fetches what a tool call needs and writes each change to the board's source at once
// (a repository through the provider API, a folder as files), so an agent knows a change
// landed when the call returns.

extension AppModel {
    private var agentEnabledKey: String { "gitkanban.agentAccessEnabled" }
    private var agentPortKey: String { "gitkanban.agentAccessPort" }
    #if DEBUG
    public static let defaultAgentPort = 47_811
    #else
    public static let defaultAgentPort = 47_810
    #endif

    /// The token lives in a file only this user can read, next to the bridge that needs to
    /// read it. (Not in the keychain: the bridge is a shell script and cannot use it, so the
    /// token is on disk either way, and a keychain item made by one build of the app makes
    /// macOS stop every other build with a permission prompt at launch.)
    private var agentTokenFile: URL { agentBridgeDirectory.appendingPathComponent("token") }

    public var agentAccessEnabled: Bool { defaults.bool(forKey: agentEnabledKey) }

    public var agentPort: Int {
        get {
            let port = defaults.integer(forKey: agentPortKey)
            #if DEBUG
            if port == 47_810 { return Self.defaultAgentPort }
            #endif
            return (1024...65_535).contains(port) ? port : Self.defaultAgentPort
        }
        set { defaults.set(newValue, forKey: agentPortKey) }
    }

    /// The token agents authenticate with, made on first use.
    public func agentToken() -> String {
        if let existing = try? String(contentsOf: agentTokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 32 { return existing }
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let manager = FileManager.default
        try? manager.createDirectory(at: agentBridgeDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data(token.utf8).write(to: agentTokenFile, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agentTokenFile.path)
        return token
    }

    /// A new token: every agent that talks HTTP directly with the old one is locked out.
    /// Agents that use the bridge pick the new one up by themselves.
    public func resetAgentToken() async {
        try? FileManager.default.removeItem(at: agentTokenFile)
        if agentAccessEnabled { await startAgentServer() }
    }

    public func setAgentAccess(_ enabled: Bool) async {
        defaults.set(enabled, forKey: agentEnabledKey)
        if enabled { await startAgentServer() } else { await stopAgentServer() }
    }

    /// Start the server when agent access is on (app launch).
    public func startAgentServerIfEnabled() async {
        if agentAccessEnabled, agentServer == nil { await startAgentServer() }
    }

    public var agentServerURL: String { "http://127.0.0.1:\(agentServerPort ?? agentPort)/mcp" }

    // MARK: Bridge

    /// Where the bridge script and its connection file live: the app's own Application
    /// Support folder, which stays put wherever the app itself is.
    public var agentBridgeDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "app.hakobs.gitkanban", isDirectory: true)
            .appendingPathComponent("AgentAccess", isDirectory: true)
    }

    public var agentBridgeScript: URL { agentBridgeDirectory.appendingPathComponent("tasks-mcp.sh") }

    /// Write the bridge an agent starts instead of talking HTTP itself, and the file that
    /// tells it the port and token. The bridge opens the app when it is not running, which
    /// a plain HTTP connection cannot do. Both files are readable by this user only.
    func writeAgentBridge() {
        let directory = agentBridgeDirectory
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // `app` is this very copy of the app: the bridge opens it by path, because opening by
            // bundle id can start another (older) copy that happens to be installed.
            let connection: [String: Any] = ["port": agentServerPort ?? agentPort, "token": agentToken(),
                                             "app": Bundle.main.bundlePath]
            let file = directory.appendingPathComponent("connection.json")
            try JSONSerialization.data(withJSONObject: connection).write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let script = AgentBridge.script(bundleID: Bundle.main.bundleIdentifier ?? "app.hakobs.gitkanban")
            try Data(script.utf8).write(to: agentBridgeScript, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agentBridgeScript.path)
        } catch {
            agentServerError = "The agent bridge could not be written: \(error.localizedDescription)"
        }
    }

    func stopAgentServer() async {
        #if canImport(Network)
        await agentServer?.stop()
        #endif
        agentServer = nil
        agentServerPort = nil
        agentServerError = nil
    }

    func startAgentServer() async {
        await stopAgentServer()
        #if canImport(Network)
        let dispatcher = makeAgentDispatcher()
        let server = MCPHTTPServer(token: agentToken(), dispatcher: dispatcher)
        do {
            agentServerPort = Int(try await server.start(port: UInt16(agentPort)))
            agentServer = server
            writeAgentBridge()
        } catch {
            let owner = MCPHTTPServer.portOwnerDescription(UInt16(agentPort))
            agentServerError = owner.map {
                "Another process (\($0)) is already using Agent Access port \(agentPort). Quit that Tasks copy, then turn Agent Access off and on again."
            } ?? "Could not listen on port \(agentPort): \(error.localizedDescription)"
        }
        #else
        agentServerError = "There is no agent server on Linux: agents use the tasks tool, which runs the tools itself."
        #endif
    }

    func makeAgentDispatcher() -> MCPDispatcher {
        MCPDispatcher(
            serverName: "tasks", serverVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1",
            instructions: AgentTools.instructions, tools: AgentTools.all
        ) { [weak self] name, arguments, client in
            guard let self else { throw AgentBoardError("The Tasks app is shutting down.") }
            return try await self.runAgentTool(name, arguments: arguments, client: client)
        }
    }

    // MARK: Boards

    /// How a tool names a board: the repository's (or folder's) name, a slash, the board's folder.
    static func agentReference(_ repo: AddedRepo, _ board: SelectedBoard) -> String {
        board.folder.isEmpty ? repo.name : "\(repo.name)/\(board.folder)"
    }

    /// The folder a repo's boards sit in ("" when they are at its root, "Tasks" for "Tasks/Pets").
    static func boardParent(of repo: AddedRepo) -> String {
        var counts: [String: Int] = [:]
        for board in repo.boards where !board.folder.isEmpty {
            counts[board.folder.lastIndex(of: "/").map { String(board.folder[..<$0]) } ?? "", default: 0] += 1
        }
        return counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? ""
    }

    /// The repo a tool call means by name; with none given, the only one there is.
    func agentRepo(_ wanted: String?) throws -> AddedRepo {
        if let key = wanted?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !key.isEmpty {
            if let repo = addedRepos.first(where: { $0.name.lowercased() == key || $0.fullName.lowercased() == key }) { return repo }
            throw AgentBoardError("No repository \"\(wanted ?? "")\" in the Tasks app. There \(addedRepos.count == 1 ? "is" : "are"): \(addedRepos.map(\.name).joined(separator: ", ")).")
        }
        if addedRepos.count == 1 { return addedRepos[0] }
        if addedRepos.isEmpty { throw AgentBoardError("The Tasks app has no repository or folder added yet. Add one in the app first.") }
        throw AgentBoardError("Say which repository: \(addedRepos.map(\.name).joined(separator: ", ")).")
    }

    /// Put a board in the sidebar (an agent used or made it), so it shows in the app too.
    @discardableResult
    func adoptBoard(folder: String, in repo: AddedRepo) -> (repo: AddedRepo, board: SelectedBoard) {
        let name = folder.split(separator: "/").last.map(String.init) ?? repo.name
        let board = SelectedBoard(folder: folder, name: name)
        if let current = addedRepos.first(where: { $0.id == repo.id }), !current.boards.contains(where: { $0.folder == folder }) {
            setBoards(current.boards + [board], for: repo.id)
        }
        let updated = addedRepos.first { $0.id == repo.id } ?? repo
        return (updated, updated.boards.first { $0.folder == folder } ?? board)
    }

    /// Folders next to a repo's boards that are not in the sidebar yet.
    func otherBoardFolders(in repo: AddedRepo) async -> [String] {
        guard let source = try? agentSource(for: repo) else { return [] }
        let parent = Self.boardParent(of: repo)
        let known = Set(repo.boards.map { $0.folder.lowercased() })
        let entries = (try? await source.list(parent)) ?? []
        return entries
            .filter { $0.kind == .directory && !$0.name.hasPrefix(".") && !["attachments", "review", "node_modules"].contains($0.name) }
            .map { parent.isEmpty ? $0.name : "\(parent)/\($0.name)" }
            .filter { !known.contains($0.lowercased()) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// The board a tool call means: its reference, or just its name or folder when only one
    /// matches. A board that is in an added repository but not in the sidebar yet is found
    /// too, and put in the sidebar.
    func agentBoard(_ wanted: String) async throws -> (repo: AddedRepo, board: SelectedBoard) {
        let key = wanted.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { throw AgentBoardError("Say which board. Use list_boards to see them.") }
        let all = addedRepos.flatMap { repo in repo.boards.map { (repo: repo, board: $0) } }
        if let exact = all.first(where: { Self.agentReference($0.repo, $0.board).lowercased() == key }) { return exact }
        let loose = all.filter {
            $0.board.name.lowercased() == key || $0.board.folder.lowercased() == key
                || $0.board.folder.split(separator: "/").last.map { $0.lowercased() } == key
        }
        if loose.count == 1 { return loose[0] }
        if loose.count > 1 {
            throw AgentBoardError("\"\(wanted)\" matches several boards: \(loose.map { Self.agentReference($0.repo, $0.board) }.joined(separator: ", ")). Use one of those.")
        }
        // Not in the sidebar: look for it in the added repositories.
        var found: [(AddedRepo, String)] = []
        for repo in addedRepos {
            let prefix = repo.name.lowercased() + "/"
            let rest = key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : (key.contains("/") ? nil : key)
            guard let rest else { continue }
            for folder in await otherBoardFolders(in: repo)
            where folder.lowercased() == rest || folder.split(separator: "/").last.map({ $0.lowercased() }) == rest {
                found.append((repo, folder))
            }
        }
        if found.count == 1 { return adoptBoard(folder: found[0].1, in: found[0].0) }
        if found.count > 1 {
            throw AgentBoardError("\"\(wanted)\" matches several boards: \(found.map { "\($0.0.name)/\($0.1)" }.joined(separator: ", ")). Use one of those.")
        }
        throw AgentBoardError("No board \"\(wanted)\". Use list_boards to see the boards, or create_board to make a new one.")
    }

    /// Where an agent's reads and writes for a repo go: straight to the provider or folder,
    /// not through the app's send-later queue, so a call that returns has really landed.
    func agentSource(for repo: AddedRepo) throws -> any BoardWritable {
        if repo.kind.isFolder {
            if let source = folderSource(for: repo) { return source }
            throw AgentBoardError("The folder \(repo.name) cannot be opened by the Tasks app right now.")
        }
        if let source = remoteSource(for: repo) { return source }
        throw AgentBoardError("The Tasks app is not signed in to the git provider. Open the app and sign in.")
    }

    /// After an agent changed a board: show it, if that board is on screen, and recount it.
    private func agentDidChange(_ repo: AddedRepo, _ folder: String) async {
        await ProviderAccess.$fresh.withValue(false) {
            await ProviderAccess.$feature.withValue(.appRefresh) {
                if activeRepo?.id == repo.id, activeBoardFolder == folder, let project = selectedProject {
                    await selectProject(project)
                }
                await loadBoardSummary(repo, folder, force: true)
            }
        }
    }

    /// An agent changed a board's review requests: show it where reviews are on screen.
    private func agentReviewsDidChange(_ repo: AddedRepo, _ folder: String) async {
        await ProviderAccess.$fresh.withValue(false) {
            if activeRepo?.id == repo.id, activeBoardFolder == folder { await loadReviews() }
            await loadReviewInbox()
        }
    }

    // MARK: Tools

    func runAgentTool(_ name: String, arguments: Data, client: String = "legacy") async throws -> String {
        let writes: Set<String> = ["create_board", "create_card", "update_card", "claim_card", "attach_file", "create_review",
                                   "handle_review_item", "handle_review_items", "close_review", "write_doc", "delete_doc", "post_update"]
        let writesImmediately = writes.contains(name)
        let call = AgentProviderCall(client: client, budget: agentProviderBudget)
        if writesImmediately { await agentWriteGate.acquire() }
        do {
            let result = try await ProviderAccess.$agent.withValue(call) {
                try await ProviderAccess.$feature.withValue(.agentAccess) {
                    try await ProviderAccess.$fresh.withValue(writesImmediately) {
                        try await runAgentToolUnlocked(name, arguments: arguments)
                    }
                }
            }
            // Some readers intentionally treat a missing directory or README as optional.
            // A budget refusal must still reach the client, even on those paths.
            try await call.check()
            if writesImmediately { await agentWriteGate.release() }
            return result
        } catch {
            if writesImmediately { await agentWriteGate.release() }
            try await call.check()
            recordRateLimit(error)
            if let providerError = error as? GitPontError, case .rateLimited = providerError {
                throw AgentBoardError(rateLimitBanner ?? "The git provider is rate-limited. Try again after it resets.")
            }
            throw error
        }
    }

    private static func nonemptyUpdateText(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func runAgentToolUnlocked(_ name: String, arguments: Data) async throws -> String {
        let args = (try? JSONSerialization.jsonObject(with: arguments) as? [String: Any]) ?? [:]
        func string(_ key: String) -> String? { (args[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func required(_ key: String) throws -> String {
            guard let value = string(key) else { throw AgentBoardError("Missing \"\(key)\".") }
            return value
        }
        func fields() throws -> [(key: String, value: AgentFieldValue)] {
            guard let raw = args["fields"] else { return [] }
            guard let object = raw as? [String: Any] else { throw AgentBoardError("\"fields\" must be an object of frontmatter keys.") }
            return try object.keys.sorted().map { key in
                guard key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
                    throw AgentBoardError("\"\(key)\" is not a frontmatter key.")
                }
                guard let value = AgentFieldValue(json: object[key] as Any) else {
                    throw AgentBoardError("\"\(key)\" must be a string, number, boolean, null or a list of strings.")
                }
                return (key, value)
            }
        }
        func json(_ value: Any) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }

        if name == "list_boards" {
            var boards: [[String: Any]] = []
            for repo in addedRepos {
                let source = repo.kind.isFolder ? "folder" : repo.fullName
                for board in repo.boards {
                    var entry: [String: Any] = ["board": Self.agentReference(repo, board), "name": board.name,
                                                "source": source, "in_app_sidebar": true]
                    entry["cards"] = boardCount(repo, board.folder)
                    boards.append(entry)
                }
                // Every other board of the repository is usable too; it joins the sidebar on first use.
                for folder in await otherBoardFolders(in: repo) {
                    boards.append(["board": "\(repo.name)/\(folder)", "name": folder.split(separator: "/").last.map(String.init) ?? folder,
                                   "source": source, "in_app_sidebar": false])
                }
            }
            return json(boards)
        }
        if name == "get_agent_guide" {
            // Text, not JSON: the guide is Markdown for the agent to read.
            guard let wanted = string("board") else { return AgentGuide.text() }
            let (repo, selected) = try await agentBoard(wanted)
            let rules = try await AgentBoard(source: try agentSource(for: repo), folder: selected.folder).rules()
            return AgentGuide.text(rules: AgentGuide.BoardRules(board: wanted, files: rules))
        }
        if name == "create_board" {
            let repo = try agentRepo(string("repository"))
            let made = try await AgentBoardFactory.create(
                source: try agentSource(for: repo), parent: Self.boardParent(of: repo), name: try required("name"),
                description: string("description"), agent: try required("agent"), lanePlaceholders: !repo.kind.isFolder)
            let adopted = adoptBoard(folder: made.folder, in: repo)
            await agentDidChange(adopted.repo, made.folder)
            return json(["board": Self.agentReference(adopted.repo, adopted.board), "folder": made.folder, "lanes": made.lanes])
        }

        let (repo, selected) = try await agentBoard(try required("board"))
        var board = AgentBoard(source: try agentSource(for: repo), folder: selected.folder, reviewCacheKey: repo.id)
        board.linkedSource = { [weak self] linked in await self?.linkedDocSource(linked) }
        switch name {
        case "get_board":
            return json(try await board.describe())
        case "get_board_rules":
            return json(try await board.rules())
        case "list_cards":
            return json(try await board.listCards(lane: string("lane"), query: string("query"), assignee: string("assignee"),
                                                 limit: args["limit"] as? Int ?? 200))
        case "get_card":
            return json(try await board.getCard(try required("card")))
        case "create_card":
            let result = try await board.createCard(title: try required("title"), lane: string("lane"), body: string("body"),
                                                    fields: try fields(), createdBy: try required("agent"))
            await agentDidChange(repo, selected.folder)
            return json(result)
        case "update_card":
            let result = try await board.updateCard(try required("card"), fields: try fields(), body: string("body"),
                                                    lane: string("lane"), activity: string("activity"), agent: try required("agent"))
            await agentDidChange(repo, selected.folder)
            return json(result)
        case "claim_card":
            let result = try await board.claimCard(try required("card"), agent: try required("agent"),
                                                   hours: args["hours"] as? Double ?? 24, branch: string("working_branch"))
            await agentDidChange(repo, selected.folder)
            return json(result)
        case "post_update":
            if let raw = args["entries"] {
                guard let entries = raw as? [[String: String]] else { throw AgentBoardError("entries must be an array of updates.") }
                let posted = try await board.postUpdateBatch(entries, agent: try required("agent"))
                let id = "\(repo.id)|\(selected.folder)"
                for entry in posted {
                    agentUpdates.insert(BoardAgentUpdate(boardID: id, boardName: selected.name, update: entry.update, path: entry.path), at: 0)
                    if entry.update.kind == .blocked {
                        await notifyAgentUpdate(.blocked, board: selected.name, text: entry.update.text, id: entry.path)
                    }
                }
                return json(["paths": posted.map(\.path)])
            }
            guard let kind = AgentUpdate.Kind(rawValue: (string("kind") ?? "").lowercased()) else {
                throw AgentBoardError("kind is progress, question, done or blocked.")
            }
            let text = try (string("summary") ?? required("text")).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw AgentBoardError("An update needs a short description.") }
            let title = try AgentBoard.updateTitle(string("title"), summary: text)
            let detail = string("detail").flatMap { Self.nonemptyUpdateText($0) }
            var images: [TaskImage] = []
            if let raw = args["images"] {
                guard let uploads = raw as? [String], uploads.count <= 4 else {
                    throw AgentBoardError("Provide up to four base64-encoded images.")
                }
                images = try uploads.map { encoded in
                    guard encoded.utf8.count <= 10_700_000, let data = Data(base64Encoded: encoded),
                          let image = TaskImage.from(data, maxPixel: 1600) else {
                        throw AgentBoardError("An update image could not be read. Use an image under 8 MB.")
                    }
                    return image
                }
            }
            var reviewID: String?
            if kind == .question {
                let result = try await board.createReview(request: nil, card: string("card"),
                    title: title, question: text, notes: detail, uploads: [],
                    questions: [Review.NewQuestion(id: "agent-question", question: text, detail: "Asked by an agent update.", allowsOther: true, options: [])],
                    agent: try required("agent"))
                reviewID = result["request"] as? String
                await agentReviewsDidChange(repo, selected.folder)
            }
            let (path, update) = try await board.postUpdate(card: string("card"), kind: kind, text: text,
                agent: required("agent"), review: reviewID, title: title, detail: detail, images: images)
            agentUpdates.insert(BoardAgentUpdate(boardID: "\(repo.id)|\(selected.folder)", boardName: selected.name, update: update, path: path), at: 0)
            if kind == .question || kind == .blocked {
                await notifyAgentUpdate(kind, board: selected.name, text: title, id: path)
            }
            return json(["path": path, "timestamp": update.timestamp, "agent": update.agent,
                         "card": update.cardID as Any? ?? NSNull(), "kind": kind.rawValue, "text": text,
                         "review": reviewID as Any? ?? NSNull(), "title": title,
                         "detail": detail as Any? ?? NSNull(), "images": update.images ?? []])
        case "attach_file":
            guard let data = Data(base64Encoded: try required("content_base64"), options: .ignoreUnknownCharacters) else {
                throw AgentBoardError("\"content_base64\" is not valid base64.")
            }
            let result = try await board.attach(try required("card"), fileName: try required("file_name"), data: data)
            await agentDidChange(repo, selected.folder)
            return json(result)
        case "list_reviews":
            return json(try await board.listReviews(state: string("state"), card: string("card"), forUser: string("for")))
        case "get_attachment":
            return json(try await board.attachmentFile(try required("card"), name: try required("name")))
        case "get_review_file":
            return json(try await board.reviewFile(request: try required("request"), path: try required("path")))
        case "create_review":
            let rawItems = args["items"] as? [[String: Any]] ?? []
            let rawQuestions = args["questions"] as? [[String: Any]] ?? []
            var notify: ReviewNotify?
            if let raw = string("notify") {
                guard let level = ReviewNotify(rawValue: raw.lowercased()) else {
                    throw AgentBoardError("\"notify\" is urgent, normal or silent.")
                }
                notify = level
            }
            let rawChecks = args["checks"] as? [[String: Any]] ?? []
            let options = try Self.agentRequestOptions(args)
            guard !rawItems.isEmpty || !rawQuestions.isEmpty || !rawChecks.isEmpty || (string("request") != nil && (notify != nil || options != nil)) else {
                throw AgentBoardError("Give \"items\" (files to judge), \"checks\" (pages to check) or \"questions\" (choices to make), with at least one entry.")
            }
            let uploads = try rawItems.map { raw -> AgentBoard.ReviewUpload in
                func text(_ key: String) -> String? { (raw[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
                guard let id = text("id"), let file = text("file_name"), let encoded = text("content_base64"),
                      let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
                    throw AgentBoardError("Every item needs \"id\", \"file_name\" and valid \"content_base64\".")
                }
                var preview: Data?
                if let encoded = text("preview_base64") {
                    guard let decoded = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), text("preview_file_name") != nil else {
                        throw AgentBoardError("A preview needs \"preview_file_name\" and valid \"preview_base64\".")
                    }
                    preview = decoded
                }
                var beforeData: Data?
                if let encoded = text("before_base64") {
                    guard let decoded = Data(base64Encoded: encoded), text("before_file_name") != nil, text("before") == nil else {
                        throw AgentBoardError("Include before_file_name with valid before_base64, or reference an existing file using before.")
                    }
                    beforeData = decoded
                } else if text("before_file_name") != nil {
                    throw AgentBoardError("before_file_name requires before_base64.")
                }
                return AgentBoard.ReviewUpload(
                    item: Review.NewItem(id: id, file: file, preview: text("preview_file_name"),
                                         before: text("before_file_name") ?? text("before"), kind: text("kind"), group: text("group"),
                                         pickOne: raw["pick_one"] as? Bool ?? false, note: text("note"), revises: text("revises"),
                                         actions: try Self.agentActions(raw, what: "item \"\(id)\"")),
                    data: data, preview: preview, before: beforeData)
            }
            let parsed = try rawQuestions.map(Self.agentQuestionWithImages)
            let questions = parsed.map(\.question)
            let images = try Self.uniqueImages(parsed.flatMap(\.images))
            let checks = try rawChecks.map(Self.agentCheck)
            let result = try await board.createReview(request: string("request"), card: string("card"), title: string("title"),
                                                      question: string("question"), notes: string("notes"), uploads: uploads,
                                                      questions: questions, checks: checks, images: images, notify: notify, options: options,
                                                      agent: try required("agent"))
            await agentReviewsDidChange(repo, selected.folder)
            return json(result)
        case "handle_review_item":
            let result = try await board.handleReviewItem(request: try required("request"), item: try required("item"),
                                                          shippedTo: string("shipped_to"), keep: args["keep"] as? Bool ?? false)
            await agentReviewsDidChange(repo, selected.folder)
            return json(result)
        case "handle_review_items":
            guard let items = args["items"] as? [String] else { throw AgentBoardError("\"items\" must be a list of item ids.") }
            let result = try await board.handleReviewItems(request: try required("request"), items: items,
                                                          keep: args["keep"] as? Bool ?? false)
            await agentReviewsDidChange(repo, selected.folder)
            return json(result)
        case "close_review":
            let result = try await board.closeReview(request: try required("request"), force: args["force"] as? Bool ?? false)
            await agentReviewsDidChange(repo, selected.folder)
            return json(result)
        case "list_docs":
            return json(await board.listDocs())
        case "get_doc":
            return json(try await board.getDoc(try required("path")))
        case "search_docs":
            return json(await board.searchDocs(try required("query")))
        case "write_doc":
            let result = try await board.writeDoc(path: string("path"), title: string("title"), text: try required("text"),
                                                  replaces: string("replaces"), agent: string("agent"))
            if activeRepo?.id == repo.id, activeBoardFolder == selected.folder { await loadDocs() }
            return json(result)
        case "delete_doc":
            let result = try await board.deleteDoc(try required("path"))
            if activeRepo?.id == repo.id, activeBoardFolder == selected.folder { await loadDocs() }
            return json(result)
        case "wait_for_reviews":
            let seconds = min(max(args["timeout_seconds"] as? Double ?? 120, 0), 240)
            return json(try await board.waitForReviews(card: string("card"), timeout: seconds))
        case "wait_for_changes":
            let seconds = min(max(args["timeout_seconds"] as? Double ?? 120, 0), 240)
            var events: Set<BoardChangeEvent>?
            if let raw = args["events"] {
                let words = (raw as? [String]) ?? (raw as? String).map { $0.split(separator: ",").map(String.init) } ?? []
                let parsed = words.map { ($0, BoardChangeEvent.parse($0)) }
                if let unknown = parsed.first(where: { $0.1 == nil }) {
                    throw AgentBoardError("Unknown event \"\(unknown.0)\". The events are \(BoardChangeEvent.allCases.map(\.rawValue).joined(separator: ", ")) (comment is activity).")
                }
                if !parsed.isEmpty { events = Set(parsed.compactMap(\.1)) }
            }
            return json(try await board.waitForChanges(card: string("card"), since: string("since"), events: events, timeout: seconds))
        default:
            throw AgentBoardError("Unknown tool \(name).")
        }
    }
}

extension AppModel {
    /// `on_accept` / `on_changes` / `on_reject` as a tool receives them: one action or a list.
    nonisolated static func agentActions(_ raw: [String: Any], what: String) throws -> ReviewActions {
        var actions = ReviewActions()
        for outcome in ReviewOutcome.allCases {
            guard let value = raw[outcome.key], !(value is NSNull) else { continue }
            let list: [Any] = (value as? [Any]) ?? [value]
            actions[outcome] = try list.map { entry in
                guard let dict = entry as? [String: Any], let to = (dict["to"] as? String)?.trimmingCharacters(in: .whitespaces), !to.isEmpty else {
                    throw AgentBoardError("\(outcome.key) of \(what) is {\"to\": \"<lane>\", \"move\"?, \"comment\"?, \"assign\"?} or a list of those.")
                }
                func text(_ key: String) -> String? { (dict[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
                return ReviewAction(move: text("move"), to: to, comment: dict["comment"] as? Bool ?? false, assign: text("assign"))
            }
        }
        return actions
    }

    /// `for`, `due` and the request's actions; `nil` when none is given.
    nonisolated static func agentRequestOptions(_ args: [String: Any]) throws -> Review.RequestOptions? {
        var assigned: [String] = []
        if let one = args["for"] as? String { assigned = [one] } else if let many = args["for"] as? [Any] {
            assigned = try many.map { entry in
                guard let id = entry as? String, !id.isEmpty else { throw AgentBoardError("\"for\" is a board user id or a list of them.") }
                return id
            }
        }
        assigned = assigned.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let due = (args["due"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let actions = try agentActions(args, what: "the request")
        guard !assigned.isEmpty || due != nil || !actions.isEmpty else { return nil }
        return Review.RequestOptions(assignedTo: assigned, due: due, actions: actions)
    }

    /// A browser check as `create_review` receives it.
    nonisolated static func agentCheck(_ raw: [String: Any]) throws -> Review.NewCheck {
        func text(_ key: String, in dict: [String: Any] = raw) -> String? {
            (dict[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        guard let id = text("id"), let url = text("url") else { throw AgentBoardError("Every check needs \"id\" and \"url\".") }
        let sizes = try (raw["sizes"] as? [Any] ?? []).map { entry -> CheckSize in
            if let name = entry as? String {
                if let preset = CheckSize.presets.first(where: { $0.id == name.lowercased() }) { return preset }
                if let (w, h) = CheckSize.dimensions(name) { return CheckSize(id: "\(w)x\(h)", label: "\(w)x\(h)", width: w, height: h) }
                throw AgentBoardError("Check \"\(id)\": size \"\(name)\" is not a preset (\(CheckSize.presets.map(\.id).joined(separator: ", "))) or WIDTHxHEIGHT.")
            }
            guard let dict = entry as? [String: Any] else { throw AgentBoardError("Check \"\(id)\": a size is a preset name, WIDTHxHEIGHT or an object.") }
            let width = (dict["width"] as? NSNumber)?.intValue, height = (dict["height"] as? NSNumber)?.intValue
            let sizeID = text("id", in: dict) ?? ((width != nil && height != nil) ? "\(width!)x\(height!)" : "")
            let preset = CheckSize.presets.first { $0.id == sizeID }
            var ua = preset?.ua ?? .default
            if let raw = text("ua", in: dict) {
                guard let value = CheckUserAgent(rawValue: raw) else { throw AgentBoardError("Check \"\(id)\": \"ua\" is mobile, desktop or default.") }
                ua = value
            }
            return CheckSize(id: sizeID, label: text("label", in: dict) ?? preset?.label ?? sizeID,
                             width: width ?? preset?.width, height: height ?? preset?.height, ua: ua)
        }
        let appearance = try (raw["appearance"] as? [Any] ?? []).map { entry -> CheckAppearance in
            guard let name = entry as? String, let value = CheckAppearance(rawValue: name.lowercased()) else {
                throw AgentBoardError("Check \"\(id)\": \"appearance\" lists light and/or dark.")
            }
            return value
        }
        let checklist = try (raw["checklist"] as? [Any] ?? []).enumerated().map { offset, entry -> CheckLine in
            if let line = entry as? String { return CheckLine(id: CheckLine.id(for: line, index: offset), text: line) }
            guard let dict = entry as? [String: Any], let line = text("text", in: dict) else {
                throw AgentBoardError("Check \"\(id)\": a checklist line is text, or {\"id\", \"text\"}.")
            }
            return CheckLine(id: text("id", in: dict) ?? CheckLine.id(for: line, index: offset), text: line)
        }
        var unique: [CheckAppearance] = []
        for value in appearance where !unique.contains(value) { unique.append(value) }
        return Review.NewCheck(id: id, url: url, title: text("title"), note: text("note"), sizes: sizes, appearance: unique,
                               checklist: checklist, revises: text("revises"), actions: try agentActions(raw, what: "check \"\(id)\""))
    }

    /// A question as `create_review` receives it.
    nonisolated static func agentQuestion(_ raw: [String: Any]) throws -> Review.NewQuestion {
        try agentQuestionWithImages(raw).question
    }

    /// A question with the pictures handed over with it. A picture is `image` (a file already
    /// in the request's folder) or `image_file_name` with `image_base64` (written there);
    /// the same on each option. `image_alt` describes it.
    nonisolated static func agentQuestionWithImages(_ raw: [String: Any]) throws -> (question: Review.NewQuestion, images: [AgentBoard.ReviewImageFile]) {
        func text(_ key: String, in dict: [String: Any] = raw) -> String? {
            (dict[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        var images: [AgentBoard.ReviewImageFile] = []
        /// The file name a picture goes by, collecting the data when it is handed over.
        func picture(_ dict: [String: Any], what: String) throws -> String? {
            let encoded = text("image_base64", in: dict)
            let given = text("image_file_name", in: dict)
            let existing = text("image", in: dict)
            if let encoded {
                guard let name = given ?? existing else {
                    throw AgentBoardError("The picture of \(what) needs \"image_file_name\" next to \"image_base64\".")
                }
                guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !data.isEmpty else {
                    throw AgentBoardError("\"image_base64\" of \(what) is not valid base64.")
                }
                images.append(AgentBoard.ReviewImageFile(file: name, data: data))
                return name
            }
            if given != nil {
                throw AgentBoardError("The picture of \(what) has \"image_file_name\" but no \"image_base64\". To use a file already in the folder, give \"image\".")
            }
            return existing
        }
        guard let id = text("id"), let question = text("question") else {
            throw AgentBoardError("Every question needs \"id\" and \"question\".")
        }
        let rawSelect = text("select")?.lowercased() ?? QuestionSelect.one.rawValue
        guard let select = QuestionSelect(rawValue: rawSelect) else {
            throw AgentBoardError("\"select\" of question \"\(id)\" is one or many.")
        }
        let questionImage = try picture(raw, what: "question \"\(id)\"")
        let options = try (raw["options"] as? [[String: Any]] ?? []).map { option -> ReviewQuestionOption in
            guard let optionID = text("id", in: option), let label = text("label", in: option) else {
                throw AgentBoardError("Every option of question \"\(id)\" needs \"id\" and \"label\".")
            }
            let image = try picture(option, what: "option \"\(optionID)\" of question \"\(id)\"")
            return ReviewQuestionOption(id: optionID, label: label, detail: text("detail", in: option),
                                        image: image, imageAlt: image == nil ? nil : text("image_alt", in: option))
        }
        return (Review.NewQuestion(id: id, question: question, detail: text("detail"), image: questionImage,
                                   imageAlt: questionImage == nil ? nil : text("image_alt"), select: select,
                                   allowsOther: raw["other"] as? Bool ?? false, options: options), images)
    }

    /// Pictures handed over for several questions: the same name with the same bytes is
    /// written once; the same name with different bytes is a mistake.
    nonisolated static func uniqueImages(_ images: [AgentBoard.ReviewImageFile]) throws -> [AgentBoard.ReviewImageFile] {
        var seen: [String: Data] = [:]
        var out: [AgentBoard.ReviewImageFile] = []
        for image in images {
            if let data = seen[image.file] {
                guard data == image.data else {
                    throw AgentBoardError("Two different pictures are both named \"\(image.file)\". Give each picture its own \"image_file_name\".")
                }
                continue
            }
            seen[image.file] = image.data
            out.append(image)
        }
        return out
    }
}

/// The bridge between an agent and the app: a stdio MCP server in a few lines of shell.
/// It forwards each JSON-RPC line to the app's HTTP endpoint, and when nothing answers it
/// opens the app in the background, waits for it, and tries again.
enum AgentBridge {
    static func script(bundleID: String) -> String {
        #"""
        #!/bin/bash
        # Tasks agent bridge. Written by the Tasks app; changes here are overwritten.
        # Usage (as an MCP server command): /bin/bash "<this file>"
        DIR="$(cd "$(dirname "$0")" && pwd)"
        CONNECTION="$DIR/connection.json"
        BUNDLE="\#(bundleID)"
        CLIENT_ID="$(/usr/bin/uuidgen)"

        load() {
          PORT="$(/usr/bin/plutil -extract port raw -o - "$CONNECTION" 2>/dev/null)"
          TOKEN="$(/usr/bin/plutil -extract token raw -o - "$CONNECTION" 2>/dev/null)"
          APP="$(/usr/bin/plutil -extract app raw -o - "$CONNECTION" 2>/dev/null)"
        }

        post() {
          printf '%s' "$1" | /usr/bin/curl -sS --max-time 300 -X POST "http://127.0.0.1:${PORT}/mcp"             -H "Authorization: Bearer ${TOKEN}" -H "X-Tasks-Client: ${CLIENT_ID}" -H "Content-Type: application/json"             -H "Accept: application/json, text/event-stream" --data-binary @- 2>/dev/null
        }

        # Open Tasks in the background and wait until it listens.
        wake() {
          if [ -n "$APP" ] && [ -d "$APP" ]; then /usr/bin/open -g "$APP" 2>/dev/null; else /usr/bin/open -g -b "$BUNDLE" 2>/dev/null; fi
          for _ in $(seq 1 60); do
            sleep 0.5
            load
            if [ -n "$PORT" ] && /usr/bin/nc -z 127.0.0.1 "$PORT" 2>/dev/null; then return 0; fi
          done
          return 1
        }

        fail() {
          local id kind
          kind="$(printf '%s' "$1" | /usr/bin/plutil -type id - 2>/dev/null)"
          id="$(printf '%s' "$1" | /usr/bin/plutil -extract id raw -o - - 2>/dev/null)"
          [ "$kind" = "string" ] && id="\"$id\""
          # A notification has no id and gets no answer.
          [ -n "$id" ] && printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"%s"}}\n' "$id" "$2"
        }

        load
        while IFS= read -r line || [ -n "$line" ]; do
          [ -z "$line" ] && continue
          response="$(post "$line")"
          status=$?
          if [ $status -ne 0 ]; then
            if wake; then
              response="$(post "$line")"
              status=$?
            fi
          fi
          if [ $status -ne 0 ]; then
            fail "$line" "The Tasks app could not be reached. Open Tasks and turn on Agent Access (account menu)."
            continue
          fi
          [ -n "$response" ] && printf '%s\n' "$response"
        done
        """#
    }
}

extension AppModel {
    /// What to tell agents about Tasks, for their CLAUDE.md / AGENTS.md: what it is, and to read the
    /// guide (`tasks guide` / `get_agent_guide`) before anything else.
    public var agentPrompt: String { AgentTools.prompt }

    /// The complete agent guide, for agents that have neither the `tasks` command nor the tools
    /// (Agent Access ▸ Copy Full Guide). The same text as `tasks guide`.
    public var agentGuide: String { AgentGuide.text() }
}

import Foundation
import Observation

enum ProjectStage: String, CaseIterable, Identifiable {
    case idea, architecture, build, testing, feedback, release

    var id: String { rawValue }

    var title: String {
        switch self {
        case .idea: "Idea"
        case .architecture: "Architecture"
        case .build: "Build"
        case .testing: "Testing"
        case .feedback: "Feedback"
        case .release: "App Store"
        }
    }

    var symbol: String {
        switch self {
        case .idea: "lightbulb"
        case .architecture: "square.3.layers.3d"
        case .build: "hammer"
        case .testing: "checkmark.shield"
        case .feedback: "bubble.left.and.bubble.right"
        case .release: "app.badge.checkmark"
        }
    }

    var agentSteps: [Int] {
        switch self {
        case .idea: [0]
        case .architecture: [0]
        case .build: [1]
        case .testing: [0]
        case .feedback: [1]
        case .release: [1, 3]
        }
    }

    var prompts: [String] {
        switch self {
        case .idea:
            ["Describe who will use the app and what they need", "Agree on the smallest useful first version"]
        case .architecture:
            ["Outline the screens, data, and navigation", "Review permissions, privacy, and project structure"]
        case .build:
            ["Review the changes Codex made", "Compile the app on this iPhone"]
        case .testing:
            ["Run project tests and review failures", "Install on this iPhone and test the main actions",
             "Test with larger text and VoiceOver"]
        case .feedback:
            ["Record what worked and what needs to change", "Fix or defer each issue before the next build"]
        case .release:
            ["Enroll in the Apple Developer Program and set up App Store Connect",
             "Create an app icon and capture screenshots from the actual app",
             "Review the name, description, privacy details, and screenshots",
             "Verify distribution signing and prepare the upload",
             "Approve the final build and store listing before submission"]
        }
    }
}

struct CodexProjectUsage: Codable {
    var turns = 0
    var meteredTurns = 0
    var input = 0
    var cachedInput = 0
    var output = 0

    mutating func record(_ tokens: CodexTurnTokens?) {
        turns += 1
        guard let tokens else { return }
        meteredTurns += 1
        input += tokens.input
        cachedInput += tokens.cachedInput
        output += tokens.output
    }

    mutating func add(_ other: CodexProjectUsage) {
        turns += other.turns
        meteredTurns += other.meteredTurns
        input += other.input
        cachedInput += other.cachedInput
        output += other.output
    }
}

struct CodexTurnTokens {
    let input: Int
    let cachedInput: Int
    let output: Int
}

struct BuildProjectReference: Identifiable {
    let id: UUID
    let title: String
}

struct ProjectBoardDestination: Codable, Equatable, Sendable {
    let repository: String
    let root: String
}

struct BuildCheckpoint: Codable, Identifiable, Sendable {
    let id: UUID
    let projectID: UUID
    let title: String
    let source: String
    let date: Date
    let notes: [String: String]
    let completed: Set<String>
    let board: ProjectBoard?
    let starterKit: BuildStarterKit?
    let starterFiles: [String: Data]?
    let appearance: BuildAppearance?

    func excludingBoard() -> Self {
        Self(id: id, projectID: projectID, title: title, source: source, date: date,
             notes: notes, completed: completed, board: nil, starterKit: starterKit, starterFiles: starterFiles, appearance: appearance)
    }
}

@MainActor @Observable
final class ProjectWorkflow {
    private struct Project: Codable {
        var id = UUID()
        var title: String?
        var notes: [String: String] = [:]
        var completed: Set<String> = []
        var checkpoints: [BuildCheckpoint] = []
        var backupRepository: String?
        var linkedRepository: String?
        var usage: CodexProjectUsage?
        var board: ProjectBoard?
        var boardDestination: ProjectBoardDestination?
        var starterKit: BuildStarterKit?
        var appearance: BuildAppearance?
    }

    private struct Library: Codable {
        var projects = [Project()]
        var selection = 0
    }

    private var library = Library()
    private var project: Project { library.projects[library.selection] }
    private let file: URL?
    private(set) var error: String?

    var checkpoints: [BuildCheckpoint] { project.checkpoints }
    var title: String? { project.title }
    var currentID: UUID? { project.title == nil ? nil : project.id }
    var linkedRepository: String? { project.linkedRepository }
    var backupRepository: String? { project.backupRepository }
    var branch: String { "gitkittie-build/" + project.id.uuidString.lowercased() }
    var workspaceSnapshot: BuildCheckpoint? {
        guard let title else { return nil }
        return snapshot(title: title, source: "", project: project)
    }
    var boardDestination: ProjectBoardDestination? { project.boardDestination }
    var board: ProjectBoard { project.board ?? .starter }
    var usage: CodexProjectUsage { project.usage ?? CodexProjectUsage() }

    var projects: [BuildProjectReference] {
        library.projects.compactMap { project in
            project.title.map { BuildProjectReference(id: project.id, title: $0) }
        }
    }

    var totalUsage: CodexProjectUsage {
        library.projects.reduce(into: CodexProjectUsage()) { total, project in
            if let usage = project.usage { total.add(usage) }
        }
    }

    init(storageURL: URL? = nil) {
        let files = FileManager.default
        do {
            let path: URL
            if let storageURL {
                path = storageURL
            } else {
                let directory = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                path = directory.appending(path: "BuildProject.json")
            }
            if files.fileExists(atPath: path.path) {
                let bytes = try Data(contentsOf: path)
                let decoder = JSONDecoder()
                if let saved = try? decoder.decode(Library.self, from: bytes),
                   saved.projects.indices.contains(saved.selection) {
                    library = saved
                } else {
                    library = Library(projects: [try decoder.decode(Project.self, from: bytes)], selection: 0)
                }
            }
            file = path
        } catch {
            file = nil
            self.error = "Unable to open the saved projects. \(error.localizedDescription)"
        }
    }

    func createProject(title: String, idea: String = "", repository: String? = nil,
                       starterKit: BuildStarterKit = .swiftUIiPhone, appearance: BuildAppearance = .standard,
                       suggestedTickets: [SuggestedProjectTicket] = [], architecture: String = "") -> Bool {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        var next = library
        var item = project.title == nil ? project : Project()
        item.title = title
        item.starterKit = starterKit
        item.appearance = appearance
        if !suggestedTickets.isEmpty {
            var board = item.board ?? .starter
            _ = board.addSuggestions(suggestedTickets)
            item.board = board
        }
        item.notes[ProjectStage.idea.rawValue] = idea
        if !architecture.isEmpty { item.notes[ProjectStage.architecture.rawValue] = architecture }
        item.linkedRepository = repository
        if project.title == nil {
            next.projects[next.selection] = item
        } else {
            next.projects.append(item)
            next.selection = next.projects.count - 1
        }
        return save(next)
    }

    func importProject(_ checkpoint: BuildCheckpoint, id: UUID, repository: String, revision: String) -> Bool {
        guard let kit = checkpoint.starterKit, !checkpoint.title.isEmpty else { return false }
        var item = Project()
        item.id = id
        item.title = checkpoint.title
        item.starterKit = kit
        item.appearance = checkpoint.appearance
        item.notes = checkpoint.notes
        item.notes[ProjectStage.idea.rawValue, default: ""] += "\n\nImported from \(repository) at \(revision)."
        item.board = checkpoint.board
        item.linkedRepository = repository
        var next = library
        if project.title == nil { next.projects[next.selection] = item }
        else { next.projects.append(item); next.selection = next.projects.count - 1 }
        return save(next)
    }

    func selectProject(_ id: UUID) -> Bool {
        guard let index = library.projects.firstIndex(where: { $0.id == id }) else { return false }
        var next = library
        next.selection = index
        return save(next)
    }

    func rename(_ title: String) {
        guard currentID != nil, !title.isEmpty else { return }
        update { $0.title = title }
    }

    func linkRepository(_ id: String?) {
        guard currentID != nil else { return }
        update {
            $0.linkedRepository = id
            if $0.backupRepository != id { $0.backupRepository = nil }
        }
    }

    func recordCodexTurn(_ tokens: CodexTurnTokens?) {
        update {
            var usage = $0.usage ?? CodexProjectUsage()
            usage.record(tokens)
            $0.usage = usage
        }
    }

    func addCodexUsage(_ additional: CodexProjectUsage) {
        update {
            var usage = $0.usage ?? CodexProjectUsage()
            usage.add(additional)
            $0.usage = usage
        }
    }

    func notes(for stage: ProjectStage) -> String { project.notes[stage.rawValue] ?? "" }

    func setNotes(_ notes: String, for stage: ProjectStage) {
        update { $0.notes[stage.rawValue] = notes }
    }

    func checked(_ offset: Int, in stage: ProjectStage) -> Bool {
        project.completed.contains(checkID(offset, stage))
    }

    func setChecked(_ value: Bool, offset: Int, stage: ProjectStage) {
        let key = checkID(offset, stage)
        update {
            if value { $0.completed.insert(key) }
            else { $0.completed.remove(key) }
        }
    }

    func count(_ stage: ProjectStage) -> Int {
        stage.prompts.indices.filter { checked($0, in: stage) }.count
    }

    func setBackupRepository(_ repository: String?) {
        update { $0.backupRepository = repository }
    }

    func setBoardDestination(_ destination: ProjectBoardDestination?) {
        update { $0.boardDestination = destination }
    }

    func captureFeedback(_ text: String, attachment: String? = nil) -> ProjectTicket? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        var next = library
        var board = next.projects[next.selection].board ?? .starter
        let first = body.split(whereSeparator: \.isNewline).first.map(String.init) ?? body
        let ticket = board.add(String(first.prefix(90)), body: body, isFeedback: true, attachment: attachment)
        next.projects[next.selection].board = board
        return save(next) ? ticket : nil
    }

    func moveTicket(_ number: Int, to lane: ProjectLane) {
        update { item in
            var board = item.board ?? .starter
            guard let index = board.tickets.firstIndex(where: { $0.number == number }) else { return }
            board.tickets[index].lane = lane
            item.board = board
        }
    }

    func addSuggestedTickets(_ suggestions: [SuggestedProjectTicket], for feedback: ProjectTicket) -> Int {
        var next = library
        var board = next.projects[next.selection].board ?? .starter
        let count = board.addSuggestions(suggestions, for: feedback)
        guard count > 0 else { return 0 }
        next.projects[next.selection].board = board
        return save(next) ? count : 0
    }

    func checkpoint(title: String, source: String, verifiedBuild: Bool = true, starterFiles: [String: Data]? = nil) -> BuildCheckpoint? {
        var next = library
        if verifiedBuild { next.projects[next.selection].completed.insert(checkID(1, .build)) }
        let updated = next.projects[next.selection]
        let checkpoint = snapshot(title: title, source: source, project: updated, starterFiles: starterFiles)
        next.projects[next.selection].checkpoints = Array(([checkpoint] + updated.checkpoints).prefix(50))
        return save(next) ? checkpoint : nil
    }

    private func snapshot(title: String, source: String, project: Project, starterFiles: [String: Data]? = nil) -> BuildCheckpoint {
        BuildCheckpoint(id: UUID(), projectID: project.id, title: title, source: source, date: Date(),
                        notes: project.notes, completed: project.completed, board: project.board ?? .starter,
                        starterKit: project.starterKit, starterFiles: starterFiles, appearance: project.appearance)
    }

    private func checkID(_ offset: Int, _ stage: ProjectStage) -> String {
        "\(stage.rawValue).\(offset)"
    }

    private func update(_ change: (inout Project) -> Void) {
        var next = library
        change(&next.projects[next.selection])
        _ = save(next)
    }

    @discardableResult
    private func save(_ next: Library) -> Bool {
        guard let file else { return false }
        do {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            library = next
            error = nil
            return true
        } catch {
            self.error = "Unable to save the project. \(error.localizedDescription)"
            return false
        }
    }
}

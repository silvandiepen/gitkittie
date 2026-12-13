import Foundation
import GitKittieKit

/// A board file source that also supports writes — the abstraction `AppModel` drives,
/// so the same board/edit flows run over the real provider API (`GitPontFileSource`)
/// or the offline in-memory demo (`InMemoryBoardSource`).
protocol BoardWritable: BoardFileSource {
    func write(path: String, text: String, message: String) async throws
    func writeData(path: String, data: Data, message: String) async throws
    func delete(path: String, message: String) async throws
    func readData(_ path: String) async throws -> Data
}

/// A source whose files have a page someone can open: in a host's web interface, or on disk.
protocol WebLinkingSource: BoardFileSource {
    /// The link to `path` for a person, nil when there is none.
    func webURL(forPath path: String) -> URL?
}

/// A source whose link to a file can depend on what the file is: a file offloaded to a bucket
/// is not at the host's page for its path (only a small pointer is), so its link is the
/// bucket's address.
protocol ResolvingWebLinkingSource: WebLinkingSource {
    func resolvedWebURL(forPath path: String) async -> URL?
}

/// A source that can change several files in one commit. A change that touches many
/// tasks at once (merging members) is then one entry in the history, not one per task.
protocol BatchWritable: BoardWritable {
    /// Write every path → text in a single commit. Returns false, having written
    /// nothing, when this source cannot do that here; the caller then writes one by one.
    func writeTexts(_ texts: [String: String], message: String) async throws -> Bool
    /// Write binary and text files together in one commit. Returns false without writing
    /// when this source cannot batch files here.
    func writeFiles(_ files: [String: Data], message: String) async throws -> Bool
    /// Delete every path in one commit. Returns false without deleting when unsupported.
    func deleteFiles(_ paths: [String], message: String) async throws -> Bool
    /// Write and delete files together in one commit (the outbox's batches). Returns false
    /// without changing anything when this source cannot do that here.
    func commitChanges(writes: [String: Data], deletes: [String], message: String) async throws -> Bool
}

extension BatchWritable {
    func writeFiles(_ files: [String: Data], message: String) async throws -> Bool { false }
    func deleteFiles(_ paths: [String], message: String) async throws -> Bool { false }
    /// Sources that only batch one kind of change: writes alone, or deletes alone.
    func commitChanges(writes: [String: Data], deletes: [String], message: String) async throws -> Bool {
        if deletes.isEmpty { return try await writeFiles(writes, message: message) }
        if writes.isEmpty { return try await deleteFiles(deletes, message: message) }
        return false
    }
}

extension GitPontFileSource: BoardWritable {}

/// A fully in-memory, writable board — used for the offline demo so the app can be
/// explored (and every edit flow tested) without connecting to a provider.
actor InMemoryBoardSource: BoardWritable {
    private var files: [String: String]
    private var datas: [String: Data] = [:]

    init(files: [String: String]) { self.files = files }

    func list(_ directory: String) -> [BoardFileEntry] {
        let prefix = directory.isEmpty ? "" : directory + "/"
        var fileNames = Set<String>()
        var dirNames = Set<String>()
        for key in Set(files.keys).union(datas.keys) where key.hasPrefix(prefix) {
            let rest = String(key.dropFirst(prefix.count))
            guard !rest.isEmpty else { continue }
            if let slash = rest.firstIndex(of: "/") {
                dirNames.insert(String(rest[..<slash]))
            } else {
                fileNames.insert(rest)
            }
        }
        return fileNames.map { BoardFileEntry(name: $0, path: prefix + $0, kind: .file) }
            + dirNames.map { BoardFileEntry(name: $0, path: prefix + $0, kind: .directory) }
    }

    func readText(_ path: String) throws -> String {
        guard let text = files[path] else {
            throw NSError(domain: "InMemoryBoardSource", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "No such file: \(path)"])
        }
        return text
    }

    func readData(_ path: String) throws -> Data {
        if let data = datas[path] { return data }
        if let text = files[path] { return Data(text.utf8) }
        throw NSError(domain: "InMemoryBoardSource", code: 404,
                      userInfo: [NSLocalizedDescriptionKey: "No such file: \(path)"])
    }

    func write(path: String, text: String, message: String) { files[path] = text }
    func writeData(path: String, data: Data, message: String) { datas[path] = data }
    func delete(path: String, message: String) { files[path] = nil; datas[path] = nil }

    /// A seeded demo workspace: one project, a backlog + pipeline lanes, sample cards.
    static func demo() -> InMemoryBoardSource {
        var files: [String: String] = [:]
        files["Test Project/README.md"] = """
        ---
        config: project
        project: "Demo Project"
        lanes:
          - id: backlog
            name: Backlog
            folder: "0. Backlog"
            status: backlog
            backlog: true
          - id: to-do
            name: "To do"
            folder: "1. To do"
            status: to-do
          - id: in-progress
            name: "In Progress"
            folder: "2. In Progress"
            status: in-progress
          - id: done
            name: Done
            folder: "3. Done"
            status: done
            terminal: true
        priorities:
          - id: P0
          - id: P1
          - id: P2
          - id: P3
        users:
          - id: sil
            name: "Sil van Diepen"
          - id: alex
            name: "Alex Rivera"
          - id: mara
            name: "Mara Chen"
        ---

        # Demo Project
        """

        func card(_ folder: String, _ id: String, _ title: String, _ status: String,
                  priority: String?, type: String?, assignee: String?, order: Int) {
            files["Test Project/\(folder)/\(id).md"] = CardText.make(
                id: id, title: title, project: "Demo Project", status: status,
                priority: priority, type: type, assignee: assignee, order: String(order),
                body: "## \(title)\n\nA sample task for the offline demo board."
            )
        }

        card("0. Backlog", "DEMO-1", "Offline sync spike", "backlog", priority: "P1", type: "feature", assignee: "alex", order: 1)
        card("0. Backlog", "DEMO-2", "Dark mode", "backlog", priority: "P2", type: "enhancement", assignee: nil, order: 2)
        card("0. Backlog", "DEMO-3", "Keyboard shortcuts", "backlog", priority: "P3", type: "enhancement", assignee: "sil", order: 3)
        card("1. To do", "DEMO-4", "Design onboarding", "to-do", priority: "P1", type: "feature", assignee: "sil", order: 1)
        card("1. To do", "DEMO-5", "Repo picker polish", "to-do", priority: "P2", type: "enhancement", assignee: "alex", order: 2)
        card("1. To do", "DEMO-9", "Swipe between lanes", "to-do", priority: "P1", type: "feature", assignee: "mara", order: 3)
        card("1. To do", "DEMO-10", "Empty-state illustrations", "to-do", priority: "P3", type: "enhancement", assignee: nil, order: 4)
        card("2. In Progress", "DEMO-6", "Board rendering", "in-progress", priority: "P0", type: "feature", assignee: "sil", order: 1)
        card("2. In Progress", "DEMO-7", "Card editor", "in-progress", priority: "P1", type: "feature", assignee: "alex", order: 2)
        card("2. In Progress", "DEMO-11", "Filter by tag and assignee", "in-progress", priority: "P1", type: "feature", assignee: "mara", order: 3)
        card("3. Done", "DEMO-8", "Connect via token", "done", priority: "P0", type: "feature", assignee: "sil", order: 1)
        card("3. Done", "DEMO-12", "GitHub sign-in flow", "done", priority: "P0", type: "feature", assignee: "mara", order: 2)
        card("3. Done", "DEMO-13", "Lane reordering", "done", priority: "P1", type: "feature", assignee: "alex", order: 3)
        card("3. Done", "DEMO-14", "Priority badges", "done", priority: "P2", type: "enhancement", assignee: "sil", order: 4)

        return InMemoryBoardSource(files: files)
    }
}

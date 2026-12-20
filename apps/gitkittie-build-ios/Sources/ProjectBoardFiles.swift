import Foundation
import GitKittieKit

enum ProjectBoardFiles {
    static let defaultRoot = "GitKittieBuild/Tasks"

    static func validRoot(_ root: String) -> Bool {
        !root.isEmpty && root.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") &&
                !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0 == "\\" }
        }
    }

    static func docs(_ checkpoint: BuildCheckpoint) -> [String: Data] {
        Dictionary(uniqueKeysWithValues: ProjectStage.allCases.map { stage in
            let notes = checkpoint.notes[stage.rawValue] ?? ""
            let checklist = stage.prompts.enumerated().map { index, text in
                let checked = checkpoint.completed.contains("\(stage.rawValue).\(index)") ? "x" : " "
                return "- [\(checked)] \(text)"
            }.joined(separator: "\n")
            return ("GitKittieBuild/Docs/\(stage.rawValue).md",
                    Data("# \(stage.title)\n\n\(notes)\n\n## Checklist\n\n\(checklist)\n".utf8))
        })
    }

    static func projectName(_ id: UUID) -> String { "Build-" + id.uuidString.lowercased() }

    static func board(_ board: ProjectBoard, projectID: UUID, title: String, root: String = defaultRoot,
                      existing: BoardConfig? = nil, shared: Bool = false) throws -> [String: Data] {
        let projectIDText = projectName(projectID)
        let projectName = shared ? projectIDText : "Project"
        let prefix = shared ? "APP" + projectID.uuidString.replacingOccurrences(of: "-", with: "").uppercased() : "APP"
        let rootPrefix = root.isEmpty ? "" : root + "/"
        let project = rootPrefix + projectName
        let laneMapping = try Dictionary(uniqueKeysWithValues: ProjectLane.allCases.map { lane in
            if let existing {
                guard let mapped = existing.lanes.first(where: { $0.status == lane.rawValue || $0.id == lane.rawValue }),
                      validRoot(mapped.folder), !mapped.folder.contains("/") else {
                    throw ExportError.missingLane(lane.name)
                }
                return (lane, mapped)
            }
            return (lane, Lane(id: lane.rawValue, name: lane.name, folder: lane.folder,
                               status: lane.rawValue, terminal: lane == .done ? true : nil))
        })
        guard Set(laneMapping.values.map(\.folder)).count == ProjectLane.allCases.count else {
            throw ExportError.duplicateFolders
        }
        let projectTitle = title.split(whereSeparator: \.isNewline).joined(separator: " ")
        var files: [String: Data] = [
            project + "/README.md": Data("---\nconfig: project\nproject: \(projectName)\n---\n\n# \(projectTitle)\n".utf8)
        ]
        if existing == nil {
            let lanes = ProjectLane.allCases.map { lane in
                var lines = ["  - id: \(lane.rawValue)", "    name: \(lane.name)", "    folder: \"\(lane.folder)\"",
                             "    status: \(lane.rawValue)"]
                if lane == .done { lines.append("    terminal: true") }
                return lines.joined(separator: "\n")
            }.joined(separator: "\n")
            files[rootPrefix + "README.md"] = Data("---\nconfig: board\nlanes:\n\(lanes)\n---\n\n# Project Tasks\n".utf8)
        }
        for lane in laneMapping.values {
            files["\(project)/\(lane.folder)/.gitkeep"] = Data()
        }
        for ticket in board.tickets {
            guard let lane = laneMapping[ticket.lane] else { continue }
            let id = String(format: "%@-%03d", prefix, ticket.number)
            let title = String(decoding: try JSONEncoder().encode(ticket.title), as: UTF8.self)
            let status = String(decoding: try JSONEncoder().encode(lane.status), as: UTF8.self)
            let attachment = ticket.attachment.map { "\n\nScreenshot in app repository: `\($0)`" } ?? ""
            let related = ticket.feedbackFor.map { String(format: "\n\nFeedback: %@-%03d", prefix, $0) } ?? ""
            let priority = existing?.priorities.first(where: { $0.id == "P2" })?.id
                ?? existing?.priorities.first?.id ?? "P2"
            let type = existing.flatMap { config in
                config.types.contains(ticket.kind) ? ticket.kind : config.types.first
            } ?? ticket.kind
            let markdown = """
            ---
            id: \(id)
            title: \(title)
            project: \(projectName)
            status: \(status)
            priority: \(String(decoding: try JSONEncoder().encode(priority), as: UTF8.self))
            type: \(String(decoding: try JSONEncoder().encode(type), as: UTF8.self))
            ---

            # \(ticket.title)

            \(ticket.body)\(attachment)\(related)

            """
            files["\(project)/\(lane.folder)/\(priority)-\(id)-ticket.md"] = Data(markdown.utf8)
        }
        return files
    }

    enum ExportError: LocalizedError {
        case missingLane(String)
        case duplicateFolders
        case invalidBoard
        var errorDescription: String? {
            switch self {
            case .missingLane(let lane): "The shared board has no compatible \(lane) lane."
            case .duplicateFolders: "The shared board uses the same folder for multiple lanes."
            case .invalidBoard: "Choose a GitKittie Tasks board or an empty folder for a new board."
            }
        }
    }
}

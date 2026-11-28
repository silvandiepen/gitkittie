import Foundation
import GitKittieKit

public enum BoardLaneStyle: String, CaseIterable, Identifiable, Sendable {
    case simple
    case agent
    public var id: String { rawValue }
}

/// Swift mirror of `packages/gitkanban-core/src/templates.ts`.
public enum BoardTemplates {
    public static func lanes(_ style: BoardLaneStyle) -> [Lane] {
        switch style {
        case .simple:
            return [
                Lane(id: "todo", name: "To do", folder: "1. To do", status: "todo"),
                Lane(id: "doing", name: "Doing", folder: "2. Doing", status: "doing"),
                Lane(id: "done", name: "Done", folder: "3. Done", status: "done", terminal: true)
            ]
        case .agent:
            return [
                Lane(id: "todo", name: "To do", folder: "1. To do", status: "todo"),
                Lane(id: "in-progress", name: "In Progress", folder: "2. In Progress", status: "in-progress"),
                Lane(id: "in-review", name: "In Review", folder: "3. In Review", status: "in-review"),
                Lane(id: "testing", name: "Testing", folder: "4. Testing", status: "testing"),
                Lane(id: "done", name: "Done", folder: "5. Done", status: "done", terminal: true)
            ]
        }
    }

    public static func files(boardName rawName: String, ownerLogin: String, style: BoardLaneStyle, createdAt: String) -> [String: String] {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).compactMap(\.first).map(String.init).joined().uppercased()
        let cardPrefix = prefix.isEmpty ? "TASK" : prefix
        let lanes = lanes(style)
        let laneYAML = lanes.map { lane in
            "  - id: \(lane.id)\n    name: \"\(lane.name)\"\n    folder: \"\(lane.folder)\"\n    status: \(lane.status)" + (lane.terminal == true ? "\n    terminal: true" : "")
        }.joined(separator: "\n")
        var files = [
            "README.md": """
            ---
            config: board
            lanes:
            \(laneYAML)
            users:
              - id: "\(ownerLogin)"
                name: "\(ownerLogin)"
                kind: human
                github: "\(ownerLogin)"
            priorities:
              - id: P0
                name: Blocker
              - id: P1
                name: High
              - id: P2
                name: Normal
              - id: P3
                name: Low
            types: [fix, feature, security, accessibility, performance, testing, release, docs, chore]
            tags: []
            review_path: review
            ---

            A GitKittie Tasks board. Cards are Markdown files inside the lane folders below each project.

            [Read about boards](https://gitkittie.com/docs#tasks-boards).
            """,
            "\(name)/README.md": """
            ---
            config: project
            project: "\(name)"
            ---

            # \(name)
            """,
            "\(name)/\(lanes[0].folder)/\(cardPrefix)-001-welcome.md": """
            ---
            id: \(cardPrefix)-001
            title: Welcome to your board
            project: "\(name)"
            status: \(lanes[0].status)
            priority: P2
            type: feature
            assignee: null
            created_by: "\(ownerLogin)"
            created_at: \(createdAt)
            updated_at: \(createdAt)
            blocked: false
            depends_on: []
            tags: []
            ---

            This is your first card. Edit it, move it, or create your own tasks.
            """
        ]
        for lane in lanes { files["\(name)/\(lane.folder)/.gitkeep"] = "" }
        return files
    }

    public static func standaloneProjectReadme(name: String, style: BoardLaneStyle) -> String {
        let laneYAML = lanes(style).map { lane in
            "  - id: \(lane.id)\n    name: \"\(lane.name)\"\n    folder: \"\(lane.folder)\"\n    status: \(lane.status)" + (lane.terminal == true ? "\n    terminal: true" : "")
        }.joined(separator: "\n")
        return """
        ---
        config: project
        project: "\(name)"
        lanes:
        \(laneYAML)
        ---

        # \(name)
        """
    }
}

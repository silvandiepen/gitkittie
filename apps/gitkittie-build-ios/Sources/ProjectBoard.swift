import Foundation

enum ProjectLane: String, CaseIterable, Identifiable, Codable, Sendable {
    case todo
    case inProgress = "in-progress"
    case inReview = "in-review"
    case testing
    case done

    var id: String { rawValue }
    var name: String {
        switch self {
        case .todo: "To do"
        case .inProgress: "In Progress"
        case .inReview: "In Review"
        case .testing: "Testing"
        case .done: "Done"
        }
    }

    var folder: String { "\((Self.allCases.firstIndex(of: self) ?? 0) + 1). \(name)" }
}

struct ProjectTicket: Codable, Identifiable, Sendable {
    let number: Int
    let title: String
    let body: String
    let kind: String
    let feedbackFor: Int?
    let isFeedback: Bool?
    var lane: ProjectLane = .todo
    var attachment: String? = nil

    var id: String { String(format: "APP-%03d", number) }
}

struct SuggestedProjectTicket: Codable, Equatable, Sendable {
    let title: String
    let details: String
}

struct ProjectBoard: Codable, Sendable {
    var tickets: [ProjectTicket] = []

    static var starter: Self {
        var board = Self()
        board.add("Define the first version", body: "Describe the user, the main problem, and the smallest useful app.", kind: "docs")
        board.add("Review the app architecture", body: "Outline screens, navigation, persistence, and permissions.", kind: "docs")
        board.add("Build the first native version", body: "Compile a working baseline on the iPhone and review the build output.", kind: "feature")
        board.add("Test on the iPhone", body: "Run the project's tests and exercise the main customer workflow.", kind: "testing")
        board.add("Review feedback", body: "Capture feedback, turn it into actionable tasks, and verify completed fixes.", kind: "testing")
        return board
    }

    @discardableResult
    mutating func add(_ title: String, body: String, kind: String = "feature", feedbackFor: Int? = nil, isFeedback: Bool? = nil, attachment: String? = nil) -> ProjectTicket {
        let ticket = ProjectTicket(number: (tickets.last?.number ?? 0) + 1, title: title, body: body,
                                   kind: kind, feedbackFor: feedbackFor, isFeedback: isFeedback, attachment: attachment)
        tickets.append(ticket)
        return ticket
    }

    mutating func addSuggestions(_ suggestions: [SuggestedProjectTicket], for feedback: ProjectTicket? = nil) -> Int {
        var known = Set(tickets.filter { $0.isFeedback != true }.map { $0.title.lowercased() })
        var added = 0
        for suggestion in suggestions.prefix(8) {
            let title = suggestion.title.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            let details = suggestion.details.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= 100, !details.isEmpty, details.count <= 2400,
                  known.insert(title.lowercased()).inserted else { continue }
            add(title, body: details, feedbackFor: feedback?.number)
            added += 1
        }
        return added
    }
}

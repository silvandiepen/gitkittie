import Foundation

/// The physical-device acceptance probe uses an isolated project and the same build,
/// personal signing, installation and test-result paths as the interactive workspace.
struct ProjectAcceptanceFixture: Codable, Sendable {
    enum Attempt: String, Codable, Sendable {
        case first, rebuild, feedback
        var receipt: String {
            switch self {
            case .first: "personal-install-result.txt"
            case .rebuild: "personal-rebuild-result.txt"
            case .feedback: "personal-feedback-rebuild-result.txt"
            }
        }
        var label: String { self == .first ? "Notebook One" : "Notebook Two" }
        var persistenceCheck: String {
            switch self {
            case .first: "Acceptance note saved"
            case .rebuild: "Acceptance note survived rebuild"
            case .feedback: "Acceptance note survived feedback rebuild"
            }
        }
    }

    let projectID: UUID
    let note: String
    var attempt: Attempt
    var completedSourceAttempt: Attempt? = nil

    init() {
        projectID = UUID()
        note = "GitKittie device acceptance " + UUID().uuidString
        attempt = .first
    }

    var testRunnerSource: String {
        ProjectTestRequest.runnerSource.replacingOccurrences(of: "let results = ProjectTests.run()",
                                                              with: "let results = ProjectTests.run() + [AcceptancePersistence.verify()]")
    }

    func persistenceSource() throws -> String {
        let quoted = String(decoding: try JSONEncoder().encode(note), as: UTF8.self)
        let verification = attempt == .first
            ? "store.set(expected, forKey: key)\n        let passed = store.string(forKey: key) == expected"
            : "let passed = store.string(forKey: key) == expected"
        return """
            import Foundation

            @MainActor enum AcceptancePersistence {
                static func verify() -> ProjectTestCase {
                    let store = UserDefaults.standard
                    let key = "starter.note"
                    let expected = \(quoted)
                    \(verification)
                    return ProjectTestCase(name: "\(attempt.persistenceCheck)", passed: passed)
                }
            }
            """
    }
}

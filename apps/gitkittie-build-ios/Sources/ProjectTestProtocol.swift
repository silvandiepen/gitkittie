import Foundation

struct ProjectTestCase: Codable, Identifiable, Sendable {
    let name: String
    let passed: Bool
    var id: String { name }
}

struct ProjectTestReport: Codable, Sendable {
    let projectID: UUID
    let date: Date
    let cases: [ProjectTestCase]

    var allPassed: Bool { !cases.isEmpty && cases.allSatisfy(\.passed) }
}

struct ProjectTestRequest: Codable, Sendable {
    let projectID: UUID
    let nonce: UUID
    let date: Date

    var launchURL: URL? {
        var components = URLComponents()
        components.scheme = "gitkittie-app-" + projectID.uuidString.lowercased()
        components.host = "test"
        components.queryItems = [URLQueryItem(name: "project", value: projectID.uuidString),
                                 URLQueryItem(name: "nonce", value: nonce.uuidString)]
        return components.url
    }

    func result(from url: URL, now: Date = Date()) -> ProjectTestReport? {
        guard now.timeIntervalSince(date) >= 0, now.timeIntervalSince(date) < 600,
              url.absoluteString.utf8.count <= 20_000,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "gitkittie-build", components.host == "test-result",
              let items = components.queryItems, items.count == 3,
              items.first(where: { $0.name == "project" })?.value == projectID.uuidString,
              items.first(where: { $0.name == "nonce" })?.value == nonce.uuidString,
              let result = items.first(where: { $0.name == "cases" })?.value,
              let data = Data(base64Encoded: result),
              let cases = try? JSONDecoder().decode([ProjectTestCase].self, from: data),
              (1...30).contains(cases.count), Set(cases.map(\.name)).count == cases.count,
              cases.allSatisfy({ !$0.name.isEmpty && $0.name.utf8.count <= 200 }) else { return nil }
        return ProjectTestReport(projectID: projectID, date: now, cases: cases)
    }

    // Included in the generated app. The user explicitly starts the suite from GitKittie Build.
    static let runnerSource = #"""
        import Foundation
        import UIKit

        struct ProjectTestCase: Codable {
            let name: String
            let passed: Bool
        }

        @MainActor
        enum ProjectTestRunner {
            static func handle(_ url: URL) {
                guard let input = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      input.host == "test", let query = input.queryItems,
                      let project = query.first(where: { $0.name == "project" })?.value,
                      let nonce = query.first(where: { $0.name == "nonce" })?.value,
                      UUID(uuidString: project) != nil, UUID(uuidString: nonce) != nil else { return }
                let results = ProjectTests.run()
                guard let data = try? JSONEncoder().encode(results) else { return }
                var output = URLComponents()
                output.scheme = "gitkittie-build"
                output.host = "test-result"
                output.queryItems = [URLQueryItem(name: "project", value: project),
                                     URLQueryItem(name: "nonce", value: nonce),
                                     URLQueryItem(name: "cases", value: data.base64EncodedString())]
                if let callback = output.url { UIApplication.shared.open(callback) }
            }
        }
        """#
}

import Foundation

struct ProjectInstallReceipt: Codable, Sendable {
    let projectID: UUID
    let bundleID: String
    let installedAt: Date
    let expires: Date?
    var archiveID: UUID? = nil
    var signingTeamID: String? = nil

    var archiveName: String? { archiveID.map { "InstalledBuild-" + $0.uuidString + ".ipa" } }

    var launchURL: URL? {
        URL(string: "gitkittie-app-" + projectID.uuidString.lowercased() + "://open")
    }
}

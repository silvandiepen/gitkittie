import Foundation

struct RecentSessionFolder: Codable, Hashable {
    let project: String
    let directory: String
}

/// What the New Session panel remembers on this device, per host: the folders recent sessions
/// selected for a session and the last agent choice used to start a session.
enum NewSessionMemory {
    static let limit = 8
    private static var defaults: UserDefaults { .standard }

    private static func foldersKey(_ host: UUID) -> String { "newSession.recentFolders.\(host.uuidString)" }
    private static func agentKey(_ host: UUID) -> String { "newSession.agent.\(host.uuidString)" }

    static func folders(host: UUID) -> [RecentSessionFolder] {
        guard let data = defaults.data(forKey: foldersKey(host)),
              let folders = try? JSONDecoder().decode([RecentSessionFolder].self, from: data) else { return [] }
        return folders
    }

    static func record(_ folder: RecentSessionFolder, host: UUID) {
        var folders = folders(host: host).filter { $0 != folder }
        folders.insert(folder, at: 0)
        if let data = try? JSONEncoder().encode(Array(folders.prefix(limit))) {
            defaults.set(data, forKey: foldersKey(host))
        }
    }

    static func agent(host: UUID) -> AgentLaunch? {
        guard let data = defaults.data(forKey: agentKey(host)) else { return nil }
        return try? JSONDecoder().decode(AgentLaunch.self, from: data)
    }

    /// Remembers the whole agent choice, or that none was chosen.
    static func setAgent(_ launch: AgentLaunch?, host: UUID) {
        if let launch, let data = try? JSONEncoder().encode(launch) {
            defaults.set(data, forKey: agentKey(host))
        } else {
            defaults.removeObject(forKey: agentKey(host))
        }
    }
}

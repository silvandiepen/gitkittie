import Foundation
import GitKittieKit
import GitPontCore

// Running without the app (the `tasks` tool on a Linux server): the agent tools answer
// JSON-RPC in this process, and a repository is added by its name instead of from a picker.

extension AppModel {
    /// One JSON-RPC message for the agent tools, answered here without the HTTP server;
    /// `nil` for a notification. The same tools and rules as the app's agent server.
    public func agentResponse(to body: Data, client: String) async -> Data? {
        await makeAgentDispatcher().respond(to: body, client: client)
    }

    /// Add `owner/name` from the signed-in provider, with no boards picked: every board in
    /// it is usable by its folder and joins the list on first use.
    @discardableResult
    public func addRepository(named fullName: String) async throws -> AddedRepo {
        guard let connection else { throw AgentBoardError("Not signed in. Run `tasks setup` first.") }
        let parts = fullName.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            throw AgentBoardError("\"\(fullName)\" is not owner/name.")
        }
        let reference = GitRepositoryReference(instance: connection.instance, namespace: parts[0], name: parts[1])
        let repository = try await connection.provider.repository(reference, context: connection.requestContext)
        return addRepo(repository)
    }

    /// Write the settings (boards, connection) to disk now. Foundation on Linux keeps them in
    /// memory until asked, and a command-line process ends right after its work.
    public func saveSettings() { defaults.synchronize() }

    /// The account signed in, when there is one.
    public var signedInLogin: String? { connection?.login }
}

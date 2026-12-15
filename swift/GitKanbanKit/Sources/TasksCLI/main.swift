import Foundation
import TasksCLIKit
#if os(Linux)
import GitKanbanKit
#endif

// `tasks`: the Tasks app's boards from a terminal. Everything lives in TasksCLIKit so it is
// tested; this only runs it. On a Mac it talks to the app. On Linux there is no app: the
// tool signs in to GitHub itself (`tasks setup`) and runs the agent tools in this process,
// and `tasks mcp` serves them to an agent over standard input and output.

#if os(Linux)
@MainActor
func linuxMain(_ arguments: [String]) async -> Int32 {
    let environment = ProcessInfo.processInfo.environment
    let model = LinuxTasks.model(environment: environment)
    switch arguments.first {
    case "setup":
        let code = await LinuxTasks.setup(model, Array(arguments.dropFirst()), environment: environment)
        model.saveSettings()
        return code
    case "mcp":
        await model.restoreForSharing()
        await LinuxTasks.serveStandardIO(model)
        model.saveSettings()
        return 0
    default:
        if !["--help", "-h", "help", "--version", "version", "tools", "guide"].contains(arguments.first ?? "--help") {
            await model.restoreForSharing()
            guard model.signedInLogin != nil else {
                FileHandle.standardError.write(Data("tasks: not set up on this machine. Run `tasks setup --repo owner/name` (it uses `gh auth token`, or GH_TOKEN).\n".utf8))
                return 3
            }
        }
        let client = TasksClient(inProcess: { body in await model.agentResponse(to: body, client: "tasks-cli-\(getppid())") })
        let code = await TasksCommand.live(environment: environment, client: client).run(arguments)
        model.saveSettings()
        return code
    }
}

enum LinuxTasks {
    /// Where the tool keeps its boards list, outbox and cache: `$XDG_DATA_HOME/gitkittie-tasks`.
    static func dataDirectory(_ environment: [String: String]) -> URL {
        let base = environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share", isDirectory: true)
        return base.appendingPathComponent("gitkittie-tasks", isDirectory: true)
    }

    @MainActor
    static func model(environment: [String: String]) -> AppModel {
        let directory = dataDirectory(environment)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return AppModel(appGroup: "app.hakobs.gitkanban.linux", keychainService: "app.hakobs.gitkanban",
                        migratesLegacyStorage: false, storageDirectory: directory)
    }

    /// `tasks setup [--repo owner/name]...`: sign in to GitHub with `GH_TOKEN`, `GITHUB_TOKEN`
    /// or `gh auth token`, then add the repositories.
    @MainActor
    static func setup(_ model: AppModel, _ arguments: [String], environment: [String: String]) async -> Int32 {
        var repos: [String] = []
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--repo", index + 1 < arguments.count { repos.append(arguments[index + 1]); index += 2; continue }
            FileHandle.standardError.write(Data("usage: tasks setup [--repo owner/name]...\n".utf8))
            return 2
        }
        guard let token = githubToken(environment) else {
            FileHandle.standardError.write(Data("tasks: no GitHub token. Sign in with `gh auth login`, or set GH_TOKEN.\n".utf8))
            return 3
        }
        await model.restoreForSharing()
        await model.connect(choice: .github, serverURL: nil, token: token, persist: true, loadRepositories: false)
        guard let login = model.signedInLogin else {
            FileHandle.standardError.write(Data("tasks: GitHub refused the token: \(model.errorMessage ?? "unknown error")\n".utf8))
            return 4
        }
        print("Signed in to GitHub as \(login).")
        for repo in repos {
            do {
                let added = try await model.addRepository(named: repo)
                print("Added \(added.fullName).")
            } catch {
                FileHandle.standardError.write(Data("tasks: could not add \(repo): \(error.localizedDescription)\n".utf8))
                return 4
            }
        }
        print("Boards: \(model.addedRepos.map(\.fullName).joined(separator: ", ")). Try `tasks boards`.")
        return 0
    }

    static func githubToken(_ environment: [String: String]) -> String? {
        for key in ["GH_TOKEN", "GITHUB_TOKEN"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { return value }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["gh", "auth", "token"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// MCP over standard input and output: one JSON-RPC message per line in, one answer per
    /// line out (none for a notification).
    @MainActor
    static func serveStandardIO(_ model: AppModel) async {
        let client = "tasks-mcp-\(getppid())"
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let answer = await model.agentResponse(to: Data(line.utf8), client: client) else { continue }
            FileHandle.standardOutput.write(answer)
            FileHandle.standardOutput.write(Data("\n".utf8))
            model.saveSettings()
        }
    }
}

let code = await linuxMain(Array(CommandLine.arguments.dropFirst()))
exit(code)
#else
let code = await TasksCommand.live().run(Array(CommandLine.arguments.dropFirst()))
exit(code)
#endif

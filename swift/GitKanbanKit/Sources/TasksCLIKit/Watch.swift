import Foundation
import TasksAgentTools

// `tasks watch` and `tasks hook`: listening to a board through the `wait_for_changes` tool.

extension Renderer {
    /// One change as one line: `card_moved GKM-12 Todo → In progress: The title`.
    public static func changeLine(_ change: [String: Any]) -> String {
        func text(_ key: String) -> String { change[key] as? String ?? "" }
        let event = text("event")
        let subject = text("card").isEmpty ? text("request") : text("card")
        let title = text("title")
        let withTitle: (String) -> String = { head in title.isEmpty ? head : (head.isEmpty ? title : "\(head): \(title)") }
        let detail: String
        switch event {
        case "card_created": detail = withTitle(text("lane").isEmpty ? "" : "in \(text("lane"))")
        case "card_moved": detail = withTitle("\(text("from")) → \(text("lane"))")
        case "card_updated": detail = withTitle("edited")
        case "card_deleted": detail = text("lane").isEmpty ? "removed" : "removed from \(text("lane"))"
        case "activity":
            let entries = change["entries"] as? [String] ?? []
            let last = (entries.last ?? "").prefix(200)
            detail = entries.count > 1 ? "\(entries.count) new entries, last: \(last)" : String(last)
        case "review_created": detail = withTitle("new review request" + (text("card").isEmpty ? "" : " on \(text("card"))"))
        case "review_decided": detail = withTitle("\(change["to_handle"] as? Int ?? 0) to handle")
        default: detail = title
        }
        let subjectText = subject.isEmpty ? "" : " \(subject)"
        return "\(event)\(subjectText)" + (detail.isEmpty ? "" : " \(detail)")
    }

    /// What `tasks hook` prints: nothing without changes.
    public static func hookSummary(board: String, changes: [[String: Any]], limit: Int = 12) -> String {
        guard !changes.isEmpty else { return "" }
        var lines = ["Tasks: \(board) changed since you last looked:"]
        lines += changes.prefix(limit).map { "- " + changeLine($0) }
        if changes.count > limit { lines.append("- … and \(changes.count - limit) more (tasks watch --board \(board) --once, or tasks list)") }
        return lines.joined(separator: "\n")
    }
}

/// A cursor kept between runs of `tasks hook`, one file per board and working directory.
struct HookState {
    let file: URL

    /// FNV-1a of `text`, to name the file.
    static func name(board: String, cwd: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in "\(board)\n\(cwd)".utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return "hook-" + String(hash, radix: 16) + ".json"
    }

    init?(environment: [String: String], board: String, cwd: String) {
        guard let directory = BoardIndex.defaultCacheFile(environment: environment)?.deletingLastPathComponent() else { return nil }
        file = directory.appendingPathComponent(Self.name(board: board, cwd: cwd))
    }

    var cursor: String? {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["cursor"] as? String
    }

    func save(cursor: String, board: String, cwd: String) {
        let object: [String: Any] = ["cursor": cursor, "board": board, "cwd": cwd]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    func clear() { try? FileManager.default.removeItem(at: file) }
}

/// Run `operation`, or give up (nil) after `seconds`.
func withDeadline<T: Sendable>(_ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }
        defer { group.cancelAll() }
        return try await group.next() ?? nil
    }
}

extension TasksCommand {
    private static let timeFormat: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "HH:mm:ss"
        return format
    }()

    /// The board a watch is on, when it comes from a card's id prefix.
    private func board(of request: WatchRequest) async throws -> String {
        switch request.board {
        case .given:
            return request.arguments["board"]?.string ?? ""
        case .fromCard(let card, let fallback):
            if let found = try await index.board(for: card).board ?? fallback { return found }
            throw CLIError.tool("Could not tell which board numbers \(card). Say which with --board (`tasks boards` lists them).")
        case .all, .none:
            throw CLIError.usage("watch: say which board: --board <board>.")
        }
    }

    /// `tasks watch`: wait, print, wait again.
    func watch(_ request: WatchRequest, json: Bool) async throws {
        var arguments = request.arguments
        let board = try await board(of: request)
        arguments["board"] = .string(board)
        var cursor = request.since
        var announced = false
        var downSince: Date?
        while true {
            var call = arguments
            if let cursor { call["since"] = .string(cursor) }
            let answer: [String: Any]
            do {
                answer = try await client.callJSON("wait_for_changes", call) as? [String: Any] ?? [:]
            } catch let error as CLIError {
                // A closed or restarting app is not the end of listening; anything else is.
                guard case .unreachable = error, !request.once else { throw error }
                if downSince == nil {
                    downSince = Date()
                    errorOutput("tasks: \(error.message) Trying again every 5 seconds.")
                }
                try await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }
            downSince = nil
            guard let next = answer["cursor"] as? String else { throw CLIError.tool("The app answered without a cursor.") }
            let changes = answer["changes"] as? [[String: Any]] ?? []
            if answer["initial"] as? Bool == true, !announced, !json, !request.once {
                errorOutput("Listening to \(board)… (Ctrl-C to stop)")
            }
            announced = true
            let time = Self.timeFormat.string(from: Date())
            for var change in changes {
                if json {
                    change["board"] = board
                    output(Self.line(change))
                } else {
                    output("\(time)  " + Renderer.changeLine(change))
                }
            }
            if json {
                var state: [String: Any] = ["cursor": next]
                if answer["initial"] as? Bool == true { state["initial"] = true }
                if answer["timed_out"] as? Bool == true { state["timed_out"] = true }
                output(Self.line(state))
            }
            cursor = next
            // `--once` without a cursor first learns where "now" is, then waits for the first change.
            if request.once, answer["initial"] as? Bool != true { return }
        }
    }

    private static func line(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// `tasks hook`: never fails, never waits long, prints only what changed.
    func hook(_ request: HookRequest, json: Bool) async {
        guard let board = request.board, !board.isEmpty else { return }
        var cwd = FileManager.default.currentDirectoryPath
        if readsHookInput {
            let data = input.stdin()
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let given = object["cwd"] as? String, !given.isEmpty {
                cwd = given
            }
        }
        let state = HookState(environment: environment, board: board, cwd: cwd)
        if request.reset { state?.clear() }
        var arguments: [String: JSONValue] = ["board": .string(board), "timeout_seconds": .number(0)]
        let saved = state?.cursor
        if let saved { arguments["since"] = .string(saved) }
        let call = arguments
        let client = self.client
        do {
            // The app may be slow to read a remote board; the hook may not be.
            guard let result = try await withDeadline(8, { try await client.call("wait_for_changes", call, wake: false) }) else { return }
            if result.isError {
                // A saved cursor the app cannot use (damaged, or from another version): start again next time.
                if result.text.hasPrefix("\"since\"") { state?.clear() }
                return
            }
            guard let answer = try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any],
                  let cursor = answer["cursor"] as? String else { return }
            state?.save(cursor: cursor, board: board, cwd: cwd)
            let changes = answer["changes"] as? [[String: Any]] ?? []
            guard saved != nil, !changes.isEmpty else { return }
            if json {
                output(Self.line(["board": board, "changes": changes]))
            } else {
                output(Renderer.hookSummary(board: board, changes: changes))
            }
        } catch {
            // Not reachable, not set up, refused: a hook says nothing.
        }
    }
}

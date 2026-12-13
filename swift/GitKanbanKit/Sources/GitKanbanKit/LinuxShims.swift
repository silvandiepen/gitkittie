import Foundation

#if !canImport(os)
// Linux has no unified logging: the same `Logger` calls write to standard error, so the
// `tasks` tool on a server shows what the app would log. Only what this package uses.
struct Logger: Sendable {
    let subsystem: String
    let category: String

    init(subsystem: String, category: String) {
        self.subsystem = subsystem
        self.category = category
    }

    func debug(_ message: LogLine) { write("debug", message) }
    func info(_ message: LogLine) { write("info", message) }
    func notice(_ message: LogLine) { write("notice", message) }
    func warning(_ message: LogLine) { write("warning", message) }
    func error(_ message: LogLine) { write("error", message) }
    func fault(_ message: LogLine) { write("fault", message) }

    private func write(_ level: String, _ message: LogLine) {
        guard ProcessInfo.processInfo.environment["TASKS_LOG"] != nil else { return }
        FileHandle.standardError.write(Data("[\(category)] \(level): \(message.text)\n".utf8))
    }
}

/// A log message with `os.Logger`'s interpolation options accepted and ignored.
struct LogLine: ExpressibleByStringInterpolation, Sendable {
    enum Privacy: Sendable { case `public`, `private`, auto, sensitive }

    struct StringInterpolation: StringInterpolationProtocol {
        var text = ""
        init(literalCapacity: Int, interpolationCount: Int) {}
        mutating func appendLiteral(_ literal: String) { text += literal }
        mutating func appendInterpolation<T>(_ value: T, privacy: Privacy = .auto) { text += String(describing: value) }
    }

    let text: String
    init(stringLiteral value: String) { text = value }
    init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }
}
#endif

#if !canImport(Darwin)
// Linux has no sandbox and no App Groups: a folder is reachable by its path, and there is
// no shared container.
extension URL {
    func startAccessingSecurityScopedResource() -> Bool { false }
    func stopAccessingSecurityScopedResource() {}
}

extension FileManager {
    func containerURL(forSecurityApplicationGroupIdentifier groupIdentifier: String) -> URL? { nil }
}
#endif

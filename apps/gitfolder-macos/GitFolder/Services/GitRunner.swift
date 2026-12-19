import Foundation
import os

protocol GitRunning: Sendable {
    func run(
        _ arguments: [String],
        in workingDirectory: URL,
        timeoutSeconds: TimeInterval,
        environment: [String: String]
    ) throws -> GitCommandResult
}

struct GitCommandResult: Equatable, Sendable {
    var exitCode: Int32
    var standardOutput: String
    var standardError: String

    var succeeded: Bool { exitCode == 0 }
}

struct GitRunner: GitRunning {
    private let gitExecutableURL: URL

    init(gitExecutableURL: URL = GitRunner.defaultGitExecutableURL()) {
        self.gitExecutableURL = gitExecutableURL
    }

    func run(
        _ arguments: [String],
        in workingDirectory: URL,
        timeoutSeconds: TimeInterval = 30,
        environment: [String: String] = [:]
    ) throws -> GitCommandResult {
        let process = Process()
        process.executableURL = gitExecutableURL
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let command = Self.commandName(arguments)
        let folder = workingDirectory.lastPathComponent
        let started = Date()
        if timeoutSeconds >= 120 {
            Self.log.info("git \(command, privacy: .public) started in \(folder, privacy: .public) (limit \(Int(timeoutSeconds))s)")
        }

        do {
            try process.run()
        } catch {
            Self.log.error("git \(command, privacy: .public) could not start: \(error.localizedDescription, privacy: .public)")
            throw GitRunnerError.launchFailed(gitExecutableURL.path, error.localizedDescription)
        }

        // Read both pipes while git runs. Reading only after it exits deadlocks as soon as git
        // writes more than a pipe holds (64 KB): a snapshot commit of thousands of files, a long
        // status. Git then waits on the write until the time limit and the sync "times out".
        let output = PipeReader(outputPipe.fileHandleForReading)
        let errors = PipeReader(errorPipe.fileHandleForReading)

        let deadline = started.addingTimeInterval(timeoutSeconds)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }

        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            Self.log.error("git \(command, privacy: .public) timed out after \(Int(timeoutSeconds))s in \(folder, privacy: .public)")
            throw GitRunnerError.timedOut
        }

        let result = GitCommandResult(
            exitCode: process.terminationStatus,
            standardOutput: String(decoding: output.finish(), as: UTF8.self),
            standardError: String(decoding: errors.finish(), as: UTF8.self)
        )
        let seconds = Date().timeIntervalSince(started)
        if !result.succeeded {
            Self.log.error("git \(command, privacy: .public) exited \(result.exitCode) after \(seconds, format: .fixed(precision: 1))s in \(folder, privacy: .public): \(String(result.standardError.prefix(300)), privacy: .public)")
        } else if seconds >= 2 || timeoutSeconds >= 120 {
            Self.log.info("git \(command, privacy: .public) took \(seconds, format: .fixed(precision: 1))s in \(folder, privacy: .public)")
        }
        return result
    }

    private static let log = Logger(subsystem: "app.hakobs.gitfolder", category: "git")

    /// The git subcommand, for the log. Options before it (`-c http.extraheader=…` carries the
    /// GitHub token) are skipped, and nothing after it is logged.
    static func commandName(_ arguments: [String]) -> String {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-c" || argument == "-C" { index += 2; continue }
            if argument.hasPrefix("-") { index += 1; continue }
            return argument
        }
        return "?"
    }

    private static func defaultGitExecutableURL() -> URL {
        let candidates = [
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/usr/local/bin/git",
            "/opt/homebrew/bin/git"
        ]

        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }

        return URL(fileURLWithPath: "/usr/bin/git")
    }
}

enum GitRunnerError: LocalizedError, Sendable {
    case launchFailed(String, String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .launchFailed(let path, let details):
            "Could not launch Git at \(path). \(details)"
        case .timedOut:
            "Git command timed out."
        }
    }
}

/// Collects everything written to a pipe on a background thread, from the moment it is made.
private final class PipeReader: Sendable {
    private let data = OSAllocatedUnfairLock(initialState: Data())
    private let done = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle) {
        Thread.detachNewThread { [data, done] in
            let all = handle.readDataToEndOfFile()
            data.withLock { $0 = all }
            done.signal()
        }
    }

    /// Everything git wrote; returns once git has closed its end of the pipe.
    func finish() -> Data {
        done.wait()
        return data.withLock { $0 }
    }
}

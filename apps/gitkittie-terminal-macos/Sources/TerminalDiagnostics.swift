import Foundation
import os

/// Loggers for finding slowness on a device: `log stream --predicate 'subsystem == "app.hakobs.gitkittie.terminal"'`
/// (Mac) or Console (iPhone). "timing" has the open path, "hang" has main-thread stalls.
enum TerminalLog {
    static let subsystem = "app.hakobs.gitkittie.terminal"
    static let timing = Logger(subsystem: subsystem, category: "timing")
    static let hang = Logger(subsystem: subsystem, category: "hang")
}

/// Times one session open, from the tap to the first screen: `tap`, `attach-request`, `controller`, `first-bytes`,
/// `first-render`. Each step is logged once with the milliseconds since the tap. Main actor only.
@MainActor enum TerminalOpenTrace {
    private static var name: String?
    private static var start = ContinuousClock.now
    private static var seen: Set<String> = []

    static func begin(_ session: String) {
        name = session
        start = .now
        seen = ["tap"]
        TerminalLog.timing.info("open \(session, privacy: .private) tap")
    }

    static func mark(_ step: String) {
        guard let name, seen.insert(step).inserted else { return }
        let elapsed = start.duration(to: .now)
        let milliseconds = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        TerminalLog.timing.info("open \(name, privacy: .private) \(step, privacy: .public) +\(milliseconds, privacy: .public) ms")
        if step == "first-render" { self.name = nil }
    }
}

/// What the main thread is doing, for the hang report. Sections that are known to be heavy say so; a stall inside one
/// is named in the log, and one that merely takes long on its own is logged when it ends.
enum TerminalHangContext {
    private static let current = OSAllocatedUnfairLock<[String]>(initialState: [])

    static var description: String { current.withLock { $0.last ?? "unknown" } }

    static func run<T>(_ label: String, _ body: () throws -> T) rethrows -> T {
        current.withLock { $0.append(label) }
        let started = ContinuousClock.now
        defer {
            current.withLock { _ = $0.popLast() }
            let elapsed = started.duration(to: .now)
            let milliseconds = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            if milliseconds >= 100 {
                TerminalLog.hang.notice("\(label, privacy: .public) took \(milliseconds, privacy: .public) ms on the main thread")
            }
        }
        return try body()
    }
}

/// Logs when the main thread has not answered for 250 ms, and again with the total once it does. On by default in debug
/// builds; elsewhere with `defaults write <bundle id> terminal.hangWatchdog -bool YES`.
final class TerminalHangWatchdog: @unchecked Sendable {
    static let shared = TerminalHangWatchdog()
    static let threshold: TimeInterval = 0.25
    private var started = false

    private var enabled: Bool {
        #if DEBUG
        return UserDefaults.standard.object(forKey: "terminal.hangWatchdog") as? Bool ?? true
        #else
        return UserDefaults.standard.bool(forKey: "terminal.hangWatchdog")
        #endif
    }

    func start() {
        guard !started, enabled else { return }
        started = true
        let thread = Thread { [threshold = Self.threshold] in
            while true {
                let answered = DispatchSemaphore(value: 0)
                let sent = ContinuousClock.now
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + threshold) == .timedOut {
                    let doing = TerminalHangContext.description
                    TerminalLog.hang.error("main thread blocked for more than \(Int(threshold * 1000), privacy: .public) ms while: \(doing, privacy: .public)")
                    answered.wait()
                    let elapsed = sent.duration(to: .now)
                    let milliseconds = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
                    TerminalLog.hang.error("main thread was blocked for \(milliseconds, privacy: .public) ms (last section: \(doing, privacy: .public))")
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        thread.name = "terminal.hang-watchdog"
        thread.qualityOfService = .utility
        thread.start()
    }
}

/// Decodes stored JSON once per change instead of once per read. Views read these values many times per redraw (once per
/// session row), and each read used to decode.
final class MemoizedDecoding<Value: Decodable> {
    private var source: Data?
    private var value: Value?

    func decode(_ data: Data, fallback: @autoclosure () -> Value) -> Value {
        if let value, source == data { return value }
        let decoded = (try? JSONDecoder().decode(Value.self, from: data)) ?? fallback()
        source = data
        value = decoded
        return decoded
    }
}

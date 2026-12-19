import Foundation

/// When a host that stops answering counts as offline.
///
/// One slow or failed poll must not turn a working host into "offline": the last good inventory stays on screen, marked
/// as updating, and the host is retried quickly. It is offline after three failures in a row spread over at least six
/// seconds, or after 25 seconds without a success.
struct TerminalHostHealth {
    static let failuresBeforeOffline = 3
    static let minimumFailingSeconds: TimeInterval = 6
    static let silenceBeforeOffline: TimeInterval = 25
    static let pollInterval: TimeInterval = 8

    private(set) var failures = 0
    private(set) var failingSince: Date?
    private(set) var lastSuccess: Date?

    mutating func succeeded(at now: Date) {
        failures = 0
        failingSince = nil
        lastSuccess = now
    }

    mutating func failed(at now: Date) {
        failures += 1
        if failingSince == nil { failingSince = now }
    }

    func isOffline(at now: Date) -> Bool {
        guard failures > 0 else { return false }
        let silentSince = lastSuccess ?? failingSince ?? now
        if now.timeIntervalSince(silentSince) >= Self.silenceBeforeOffline { return true }
        return failures >= Self.failuresBeforeOffline
            && now.timeIntervalSince(failingSince ?? now) >= Self.minimumFailingSeconds
    }

    /// Seconds until the next try: the normal poll while all is well, else 1, 2, 4 s… up to the normal poll.
    var retryDelay: TimeInterval {
        failures == 0 ? Self.pollInterval : min(Self.pollInterval, pow(2, Double(failures - 1)))
    }
}

/// What the browser knows about each host's health and freshness. A reference type that nothing observes: the
/// timestamps change every poll, and writing them to view state redrew the whole window eight seconds apart.
final class TerminalHostHealthBook {
    private var health: [UUID: TerminalHostHealth] = [:]
    private(set) var lastSeen: [UUID: Date] = [:]
    private(set) var sourceSeen: [UUID: [String: Date]] = [:]
    /// What was last written for the share extension's session list (iOS), so a poll does not read the file again.
    #if os(iOS)
    var publishedScreenshotTargets: [TerminalScreenshotTarget]?
    #endif

    subscript(id: UUID) -> TerminalHostHealth {
        get { health[id] ?? TerminalHostHealth() }
        set { health[id] = newValue }
    }

    func succeeded(_ id: UUID, sources: Set<String>, at now: Date) {
        health[id, default: TerminalHostHealth()].succeeded(at: now)
        lastSeen[id] = now
        var seen = sourceSeen[id] ?? [:]
        for source in sources { seen[source] = now }
        sourceSeen[id] = seen
    }

    func failed(_ id: UUID, at now: Date) -> TerminalHostHealth {
        health[id, default: TerminalHostHealth()].failed(at: now)
        return health[id] ?? TerminalHostHealth()
    }

    /// The wait before the next round of polling: the shortest retry among hosts that are failing.
    func nextDelay(for ids: [UUID]) -> TimeInterval {
        ids.map { self[$0].retryDelay }.min() ?? TerminalHostHealth.pollInterval
    }

    private var statsPublished: [UUID: Date] = [:]

    /// Device statistics are shown as they were up to 30 seconds ago, unless something other than load changed.
    func shouldPublishStats(_ load: Double, for id: UUID, current: TerminalDeviceStats?, new: TerminalDeviceStats,
                            at now: Date) -> Bool {
        guard let current, let last = statsPublished[id] else {
            statsPublished[id] = now
            return true
        }
        let steady = current.platform == new.platform && current.terminal_host == new.terminal_host
            && current.logical_cpus == new.logical_cpus && current.memory_bytes == new.memory_bytes
        guard !steady || now.timeIntervalSince(last) >= 30 else { return false }
        statsPublished[id] = now
        return true
    }

    func forget(_ id: UUID) {
        health[id] = nil
        lastSeen[id] = nil
        sourceSeen[id] = nil
    }
}

/// The counter that tells a refresh whether a newer one has started. A class so that bumping it does not redraw views.
final class InventoryRevisions {
    private var values: [UUID: Int] = [:]

    subscript(_ id: UUID, default fallback: Int) -> Int {
        get { values[id] ?? fallback }
        set { values[id] = newValue }
    }
}

import Foundation
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What the inbox remembers on this device: the done / later state each host last confirmed, the changes not yet
/// confirmed, the last change (for Undo) and what stopped waiting while the app ran (the Handled tier's reasons).
///
/// The state itself lives on the host (`host/inbox.py`), so marking an item done on the iPhone clears it on the Mac.
/// Writes follow the sidebar layout's pattern: the whole item map goes back with the revision it started from; a
/// stale write returns the host's current map, the changes are applied to that and written again.
@MainActor @Observable final class TerminalInboxModel {
    struct Change: Identifiable {
        let id = UUID()
        let hostID: UUID
        let key: String
        /// nil removes the entry.
        let entry: TerminalRemoteInbox.Entry?
    }

    /// The last mark, for the toast and Undo.
    struct UndoNotice: Identifiable, Equatable {
        struct Restore: Equatable {
            let hostID: UUID
            let key: String
            let previous: TerminalRemoteInbox.Entry?
        }

        let id = UUID()
        let title: String
        /// What to put back; more than one after Clear All.
        let restores: [Restore]
    }

    /// Something that waited on the person and has stopped without being marked done here.
    struct Resolved: Identifiable, Equatable {
        let id: String
        let hostName: String
        let sessionName: String
        let reason: String
        let at: Date
    }

    private(set) var bases: [UUID: TerminalRemoteInbox] = [:]
    private var pending: [UUID: [Change]] = [:]
    private var flushing: Set<UUID> = []
    private var hosts: [UUID: TerminalHost] = [:]
    var undoNotice: UndoNotice?
    var error: String?
    private(set) var resolved: [Resolved] = []
    private var lastNeedsYou: [String: TerminalInboxItem] = [:]
    @ObservationIgnored private var noticeTimer: Task<Void, Never>?
    static let resolvedLimit = 30
    static let resolvedFor: TimeInterval = 24 * 3600

    /// The name this device gives itself in the shared state ("approved on iPhone").
    static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }

    // MARK: Reading

    /// The entries of a host with this device's unconfirmed changes applied.
    func entries(on hostID: UUID) -> [String: TerminalRemoteInbox.Entry] {
        var entries = bases[hostID]?.items ?? [:]
        for change in pending[hostID] ?? [] { entries[change.key] = change.entry }
        return entries
    }

    func entry(for item: TerminalInboxItem) -> TerminalRemoteInbox.Entry? { entries(on: item.host.id)[item.key] }

    /// Whether an item is put away: marked done, or snoozed and not yet back.
    func isHidden(hostID: UUID, key: String, now: Date = .now) -> Bool {
        guard let entry = entries(on: hostID)[key] else { return false }
        return Self.hides(entry, now: now)
    }

    nonisolated static func hides(_ entry: TerminalRemoteInbox.Entry, now: Date) -> Bool {
        switch entry.state {
        case "done": return true
        case "later": return Double(entry.until ?? 0) > now.timeIntervalSince1970
        default: return false
        }
    }

    /// The tiers to show, with put-away items left out.
    func visible(_ items: [TerminalInboxItem], now: Date = .now) -> [TerminalInboxItem] {
        items.filter { !isHidden(hostID: $0.host.id, key: $0.key, now: now) }
    }

    /// How many items wait on the person right now.
    func needsYouCount(_ items: [TerminalInboxItem], now: Date = .now) -> Int {
        visible(items, now: now).filter { $0.tier == .needsYou }.count
    }

    // MARK: Receiving

    func receive(_ remote: TerminalRemoteInbox, from host: TerminalHost) {
        hosts[host.id] = host
        if bases[host.id]?.revision != remote.revision { bases[host.id] = remote }
        flush(host.id)
    }

    /// Notes what left the Needs you tier since the last look, for the Handled section. `live` names the sessions
    /// the hosts still list (`liveKey`): an item whose session is gone was not handled, it ended.
    func track(_ items: [TerminalInboxItem], live: Set<String>, now: Date = .now) {
        let current = Dictionary(items.filter { $0.tier == .needsYou }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, old) in lastNeedsYou where current[id] == nil {
            // Marked done or snoozed, here or on another device: put away on purpose, not handled.
            if isHidden(hostID: old.host.id, key: old.key, now: now) { continue }
            guard let session = old.session, live.contains(Self.liveKey(hostID: old.host.id, session: session)) else { continue }
            resolved.insert(Resolved(id: id, hostName: old.host.name, sessionName: old.sessionName,
                                     reason: Self.resolution(for: old.kind), at: now), at: 0)
        }
        resolved.removeAll { now.timeIntervalSince($0.at) > Self.resolvedFor }
        if resolved.count > Self.resolvedLimit { resolved.removeLast(resolved.count - Self.resolvedLimit) }
        lastNeedsYou = current
    }

    nonisolated static func liveKey(hostID: UUID, session: TerminalSession) -> String {
        "\(hostID.uuidString)|\(session.folderKey)"
    }

    nonisolated static func resolution(for kind: TerminalInboxKind) -> String {
        switch kind {
        case .approval: "Approved or declined"
        case .question: "Answered"
        case .waiting: "Replied to"
        case .attention: "No longer needs attention"
        case .limit: "Limit cleared or switched"
        case .error: "Restored"
        default: "No longer waiting"
        }
    }

    // MARK: Marking

    func markDone(_ item: TerminalInboxItem) {
        mark(item, entry: .init(state: "done", until: nil, at: Self.now, by: Self.deviceName), title: "Marked done")
    }

    func snooze(_ item: TerminalInboxItem, until: Date = TerminalInbox.tomorrowMorning(after: .now)) {
        mark(item, entry: .init(state: "later", until: Int(until.timeIntervalSince1970), at: Self.now, by: Self.deviceName),
             title: "Back tomorrow at 8:00")
    }

    /// Takes an item back from done or later.
    func restore(_ item: TerminalInboxItem) {
        mark(item, entry: nil, title: "Back in the inbox")
    }

    func undo() {
        guard let notice = undoNotice else { return }
        undoNotice = nil
        noticeTimer?.cancel()
        for restore in notice.restores { apply(Change(hostID: restore.hostID, key: restore.key, entry: restore.previous)) }
    }

    /// Marks every given item done as one step with one Undo. Items that cannot be marked are left alone.
    func markAllDone(_ items: [TerminalInboxItem]) {
        let markable = items.filter(\.canMark)
        guard !markable.isEmpty else { return }
        var restores: [UndoNotice.Restore] = []
        for item in markable {
            hosts[item.host.id] = item.host
            restores.append(.init(hostID: item.host.id, key: item.key, previous: entry(for: item)))
            apply(Change(hostID: item.host.id, key: item.key,
                         entry: .init(state: "done", until: nil, at: Self.now, by: Self.deviceName)))
        }
        show(UndoNotice(title: markable.count == 1 ? "Marked done" : "Cleared \(markable.count) items", restores: restores))
    }

    private func show(_ notice: UndoNotice) {
        undoNotice = notice
        noticeTimer?.cancel()
        noticeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            if self?.undoNotice?.id == notice.id { self?.undoNotice = nil }
        }
    }

    private static var now: Int { Int(Date.now.timeIntervalSince1970) }

    private func mark(_ item: TerminalInboxItem, entry: TerminalRemoteInbox.Entry?, title: String) {
        guard item.canMark else { return }
        hosts[item.host.id] = item.host
        let previous = self.entry(for: item)
        apply(Change(hostID: item.host.id, key: item.key, entry: entry))
        guard entry != nil else { return }
        show(UndoNotice(title: title, restores: [.init(hostID: item.host.id, key: item.key, previous: previous)]))
    }

    private func apply(_ change: Change) {
        pending[change.hostID, default: []].append(change)
        flush(change.hostID)
    }

    // MARK: Writing

    private func flush(_ hostID: UUID) {
        guard !flushing.contains(hostID), !(pending[hostID] ?? []).isEmpty, let host = hosts[hostID] else { return }
        flushing.insert(hostID)
        Task { @MainActor in
            defer { flushing.remove(hostID) }
            var conflicts = 0
            while let batch = pending[hostID], !batch.isEmpty, let base = bases[hostID] {
                let sent = Set(batch.map(\.id))
                var items = base.items
                for change in batch { items[change.key] = change.entry }
                do {
                    switch try await TerminalHTTP.saveInbox(items, baseRevision: base.revision, on: host) {
                    case .saved(let saved):
                        bases[hostID] = saved
                        pending[hostID]?.removeAll { sent.contains($0.id) }
                    case .conflict(let current):
                        conflicts += 1
                        guard conflicts < 6 else { throw TerminalHostError.detail("The inbox keeps changing on another device.") }
                        bases[hostID] = current
                    }
                } catch {
                    pending[hostID] = nil
                    self.error = "The inbox change was not saved: \(error.localizedDescription)"
                    return
                }
            }
        }
    }
}

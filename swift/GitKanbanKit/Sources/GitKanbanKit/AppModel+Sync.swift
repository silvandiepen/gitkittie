import Foundation
import GitKittieKit
import GitPontCore

// Sending the outbox and showing what is in it. See `Outbox.swift`.

extension AppModel {
    /// Something is waiting to be sent, or is being sent right now.
    public var hasUnsentChanges: Bool { syncItems.contains { $0.state != .failed } }
    /// A change is waiting to be sent, including one made in the last few seconds that the
    /// list does not show yet (see `outboxDidChange`): what quitting waits for.
    public var hasChangesToSend: Bool { hasUnsentChanges || outboxFlushTask != nil }
    /// Writes the provider refused. They stay until retried or discarded.
    public var failedSyncItems: [OutboxOperation] { syncItems.filter { $0.state == .failed } }
    /// Refused writes that a retry could still send.
    public var retryableFailedSyncItems: [OutboxOperation] { failedSyncItems.filter { !unsendableSyncIDs.contains($0.id) } }
    /// A refused write that can never be sent: nothing of it is on this device.
    public func isUnsendable(_ item: OutboxOperation) -> Bool { unsendableSyncIDs.contains(item.id) }

    /// Re-read the outbox from disk (the share extension writes to it too).
    public func refreshSyncItems() async {
        let items = await outbox.operations()
        var unsendable: Set<String> = []
        for item in items where item.state == .failed {
            if !(await outbox.canSend(item)) { unsendable.insert(item.id) }
        }
        syncItems = items
        unsendableSyncIDs = unsendable
        syncReceipts = await outbox.receipts()
    }

    /// A write was just saved (it is on disk already): send it once the burst it belongs to
    /// is over, so a burst is one commit. That is 3 seconds after the last change, and never
    /// more than 20 seconds after the first. Going to the background, quitting, pulling to
    /// refresh or coming back online send at once (`flushOutbox`).
    func outboxDidChange() {
        guard !isCreatingGeneratedTickets else { return }
        let now = Date()
        let started = outboxBurstStartedAt ?? now
        outboxBurstStartedAt = started
        let delay = max(0, min(Self.outboxIdleDelay, Self.outboxMaxDelay - now.timeIntervalSince(started)))
        outboxFlushTask?.cancel()
        outboxFlushTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.outboxFlushTask = nil
            self.outboxBurstStartedAt = nil
            await self.refreshSyncItems()
            await self.flushOutbox()
            // A change saved while that flush ran (it skipped a second flush): its own turn.
            if self.rateLimitResetAt == nil, self.outboxFlushTask == nil,
               await self.outbox.operations().contains(where: { $0.state == .pending && $0.note == nil }) {
                self.outboxDidChange()
            }
        }
    }

    static let outboxIdleDelay: TimeInterval = 3
    static let outboxMaxDelay: TimeInterval = 20

    /// Send everything that is waiting. Safe to call at any time and from anywhere: only
    /// one flush runs at once, and a missing connection just leaves things waiting.
    /// Returns how many writes went out.
    @discardableResult
    public func flushOutbox() async -> Int {
        await ProviderAccess.$feature.withValue(.outbox) {
            await ProviderAccess.$agent.withValue(nil) {
                await ProviderAccess.$fresh.withValue(true) { await flushOutboxRemotely() }
            }
        }
    }

    private func flushOutboxRemotely() async -> Int {
        guard !isDemo else { return 0 }
        if rateLimitResetAt.map({ $0 > Date() }) == true {
            ensureRateLimitResumeScheduled()
            return 0
        }
        isSyncing = true
        defer { isSyncing = false }
        let repos = addedRepos
        let sent = await outbox.flush(
            resolve: { [weak self] key in
                if key == Self.legacyReviewRepoKey { return await self?.legacyReviewRemoteSource() }
                guard let repo = repos.first(where: { $0.id == key }) else { return nil }
                return await self?.remoteSource(for: repo)
            },
            changed: { [weak self] in await self?.refreshSyncItems() },
            onHost: { [store = readCache.store] repo, path in await store.hasFile(repo: repo, path: path) })
        await refreshSyncItems()
        if let reset = await outbox.rateLimitResetAt(), reset > Date() {
            recordRateLimit(GitPontError.rateLimited(resetAt: reset, retryAfter: nil))
        }
        // A refused write is not put in `errorMessage`: it shows where its actions are
        // (the activity list on iOS, the "Not sent" banner on both apps).
        return sent
    }

    public func retrySync(_ item: OutboxOperation) async {
        guard rateLimitResetAt.map({ $0 <= Date() }) ?? true else { return }
        do { try await outbox.retry(item.id) } catch { errorMessage = error.localizedDescription }
        await refreshSyncItems()
        await flushOutbox()
    }

    /// Retry every refused write that can still be sent. One whose content is gone stays
    /// as it is: sending it again would only fail again.
    public func retryAllFailedSync() async {
        guard rateLimitResetAt.map({ $0 <= Date() }) ?? true else { return }
        do {
            for item in retryableFailedSyncItems { try await outbox.retry(item.id) }
        } catch {
            errorMessage = error.localizedDescription
        }
        await refreshSyncItems()
        await flushOutbox()
    }

    /// Give up on a write. The change it carried is lost; reload to see the server's state.
    public func discardSync(_ item: OutboxOperation) async {
        do { try await outbox.discard(item.id) } catch { errorMessage = error.localizedDescription }
        await refreshSyncItems()
        if let project = selectedProject, transientListing == nil { await selectProject(project) }
        await refreshReviews()
    }

    /// What a queued write carries, to show before it is retried or discarded, so nothing
    /// goes without the person seeing what it was.
    public func queuedChange(_ item: OutboxOperation) async -> QueuedChange {
        let content: QueuedChange.Content
        switch item.kind {
        case .delete:
            content = .deletion
        case .write:
            if let data = await outbox.data(for: item) {
                content = String(data: data, encoding: .utf8).map(QueuedChange.Content.text) ?? .binary(bytes: data.count)
            } else {
                content = .missing
            }
        }
        return QueuedChange(operation: item, content: content, edits: await outbox.reviewEdits(for: item) ?? [])
    }
}

/// A queued write as it can be shown: its content and, for a review request, what the
/// reviewer did.
public struct QueuedChange: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        /// The file as the write would leave it.
        case text(String)
        /// A file that is not text (an image), of this many bytes.
        case binary(bytes: Int)
        /// The write removes the file.
        case deletion
        /// Nothing was stored on this device for it.
        case missing
    }

    public var operation: OutboxOperation
    public var content: Content
    /// For a review request: the decisions, answers and comments it carries, which are
    /// what is sent.
    public var edits: [ReviewEdit]

    public var id: String { operation.id }

    /// The reviewer's edits in words, one per line, for showing and copying.
    public var editLines: [String] {
        edits.map { edit in
            let when = Review.timestamp(edit.at)
            switch edit {
            case .decision(let item, let status, let by, _):
                return "\(item): \(status.title) by \(by) at \(when)"
            case .comment(let item, let by, let text, let image, _):
                return "\(item): comment by \(by) at \(when): \(text)" + (image.map { " [\($0)]" } ?? "")
            case .answer(let question, let choices, let other, let by, _):
                return "\(question): answered \((choices + [other].compactMap { $0 }).joined(separator: ", ")) by \(by) at \(when)"
            case .questionComment(let question, let by, let text, let image, _):
                return "\(question): comment by \(by) at \(when): \(text)" + (image.map { " [\($0)]" } ?? "")
            case .checkDecision(let check, let status, let by, _):
                return "\(check): \(status.title) by \(by) at \(when)"
            case .checkAnswer(let check, let key, let line, let result, let note, _, let by, _):
                return "\(check) \(key) \(line): \(result?.rawValue ?? "cleared")\(note.map { " (\($0))" } ?? "") by \(by) at \(when)"
            case .checkScreenshot(let check, let key, let path, _, let by, _):
                return "\(check) \(key): screenshot \(path) by \(by) at \(when)"
            case .checkComment(let check, let by, let text, _):
                return "\(check): comment by \(by) at \(when): \(text)"
            case .requestComment(let by, let text, _):
                return "request: comment by \(by) at \(when): \(text)"
            case .actionRun(let run):
                return "\(run.card): \(run.result.rawValue) to \(run.to) by \(run.by) at \(when)"
            case .actionUndo(let card, _, _):
                return "\(card): review move undone at \(when)"
            }
        }
    }
}

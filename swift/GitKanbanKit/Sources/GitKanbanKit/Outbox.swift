#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GitKittieKit
import GitPontCore

// Writes to a hosted provider go through an outbox.
//
// A write is saved to disk first and sent afterwards, in order, in the background. So
// creating or editing a card never waits for the network, works with no connection at
// all, and survives the app (or the share extension) being closed mid-send: whatever is
// still in the outbox is sent the next time anything flushes it.
//
// `OutboxSource` is the piece the rest of the app sees. It wraps the real source: writes
// become outbox entries, and reads are overlaid with the entries not sent yet, so a card
// you just made is on the board straight away. Reads that fail for lack of a connection
// fall back to the last copy read (`ReadCache`), which is what makes the board usable
// offline.

/// One write waiting to be sent, or one that was refused.
public struct OutboxOperation: Codable, Identifiable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case write, delete }
    public enum State: String, Codable, Sendable { case pending, sending, failed }

    public var id: String
    /// Which added repo the write belongs to (`AddedRepo.id`).
    public var repoKey: String
    public var kind: Kind
    public var path: String
    /// The commit message, which doubles as the line shown in the activity list.
    public var message: String
    public var createdAt: Date
    public var state: State
    /// Why it has not gone out: the refusal, or that there is no connection.
    public var note: String?
    public var attempts: Int
    /// For a review request: what the reviewer did. Sent by applying it again onto the
    /// file as it is on the server then, not by sending the copy in the blob (`ReviewEdits.swift`).
    public var review: [ReviewEdit]?
    var newTask: NewTask?

    struct NewTask: Codable, Sendable, Equatable {
        let cardID: String
        let boardFolder: String
        let laneFolders: [String]

        var lanePaths: Set<String> { Set(laneFolders.map { path(in: $0) }) }
        var attachmentsPrefix: String { path(in: "attachments/\(cardID)") + "/" }

        private func path(in folder: String) -> String {
            boardFolder.isEmpty ? folder : boardFolder + "/" + folder
        }

        func matches(_ path: String) -> Bool {
            let file = path.split(separator: "/").last.map(String.init) ?? path
            return file == cardID + ".md" || (
                cardID.range(of: #"^[A-Z][A-Z0-9]*-\d+$"#, options: .regularExpression) != nil
                && file.hasSuffix(".md") && file.hasPrefix(cardID + "-")
            )
        }

        func includes(_ path: String) -> Bool {
            path.hasPrefix(attachmentsPrefix) || (lanePaths.contains(Outbox.parentPath(of: path)) && matches(path))
        }
    }

    /// The name of the file holding this write's bytes, next to the index.
    var blobName: String { "\(id).blob" }

    /// Which file of which repo it is for.
    var fileKey: String { "\(repoKey)|\(path)" }

    /// A write to a review request, sent by merging rather than by replacing the file. Writes
    /// queued before the outbox kept edits carry only the whole file; their edits are read
    /// back from that copy (`Review.edits(inSnapshot:)`).
    public var mergesReview: Bool {
        kind == .write && (review != nil || path.split(separator: "/").last.map(String.init) == Review.fileName)
    }
}

/// A write that went out, kept for the activity list.
public struct OutboxReceipt: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var message: String
    public var path: String
    public var sentAt: Date
    /// What happened to it on the way, when that is worth saying (a review edit the server
    /// already had a newer answer for).
    public var note: String?
}

/// Why the outbox could not do what it was asked.
public enum OutboxError: LocalizedError, Equatable {
    /// The change could not be stored on this device, so it was not queued at all.
    case notSaved(path: String, reason: String)
    /// The queue's index could not be read or written.
    case index(reason: String)
    /// A queued write whose content is not on this device.
    case contentMissing(path: String)

    public var errorDescription: String? {
        switch self {
        case .notSaved(let path, let reason):
            return "Not saved: \(path) could not be stored on this device (\(reason)). Free up some space and make the change again."
        case .index(let reason):
            return "The list of changes waiting to be sent could not be updated (\(reason))."
        case .contentMissing(let path):
            return "Nothing was stored on this device for this change to \(path) (the disk was probably full when it was made), so it cannot be sent. Discard it and make the change again."
        }
    }
}

/// The saved queue of writes. Shared on disk by the app and its extensions, so every
/// change re-reads the index under a file lock first.
public actor Outbox {
    private let directory: URL
    private var indexURL: URL { directory.appendingPathComponent("outbox.json") }
    private var receiptsURL: URL { directory.appendingPathComponent("sent.json") }
    private var lockURL: URL { directory.appendingPathComponent("outbox.lock") }
    private var flushLockURL: URL { directory.appendingPathComponent("flush.lock") }

    /// The index as last read, with the file's modification date it was read at.
    private var cached: [OutboxOperation] = []
    private var cachedStamp: Date?
    private var isFlushing = false
    private var blockedUntil: Date?

    func rateLimitResetAt() -> Date? { blockedUntil }

    public init(directory: URL) {
        self.directory = directory
        // A folder that cannot be made here makes the first write throw, with the reason.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: Reading

    /// The index on disk. No file is an empty queue; a file that cannot be read or decoded
    /// is an error, never an empty queue: the next change would otherwise write over every
    /// change still in it.
    private func readIndex() throws -> [OutboxOperation] {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: indexURL.path))?[.modificationDate] as? Date
        guard let stamp else {
            guard !FileManager.default.fileExists(atPath: indexURL.path) else {
                throw OutboxError.index(reason: "the list cannot be read")
            }
            cached = []
            cachedStamp = nil
            return []
        }
        if stamp != cachedStamp {
            do {
                cached = try JSONDecoder().decode([OutboxOperation].self, from: Data(contentsOf: indexURL))
            } catch {
                throw OutboxError.index(reason: error.localizedDescription)
            }
            cachedStamp = stamp
        }
        return cached
    }

    /// Everything waiting or refused, oldest first. When the index cannot be read, the
    /// last list read: the writes are still on disk and nothing is changed until it reads.
    public func operations() -> [OutboxOperation] {
        (try? readIndex()) ?? cached
    }

    /// Writes that went out recently. Only for the activity list: when the file is gone or
    /// unreadable there is nothing to lose, so it reads as empty.
    public func receipts() -> [OutboxReceipt] {
        (try? JSONDecoder().decode([OutboxReceipt].self, from: Data(contentsOf: receiptsURL))) ?? []
    }

    /// The bytes a write carries; `nil` when there are none on disk.
    public func data(for operation: OutboxOperation) -> Data? {
        let url = directory.appendingPathComponent(operation.blobName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// What a write changes in a review request: its own edits, or for one queued before
    /// edits were kept, those read back from its copy of the file. `nil` when it is not a
    /// review write, or its copy is not on this device.
    public func reviewEdits(for operation: OutboxOperation) -> [ReviewEdit]? {
        guard operation.mergesReview else { return nil }
        if let edits = operation.review { return edits }
        guard let data = data(for: operation), let text = String(data: data, encoding: .utf8) else { return nil }
        return Review.edits(inSnapshot: text)
    }

    /// Whether a write still carries something to send. A write whose content is not on this
    /// device (made while the disk was full, ARVIK-471) can never go out: retrying it only
    /// fails again, so it can only be removed.
    public func canSend(_ operation: OutboxOperation) -> Bool {
        switch operation.kind {
        case .delete: return true
        case .write: return operation.mergesReview ? reviewEdits(for: operation) != nil : data(for: operation) != nil
        }
    }

    // MARK: Changing

    /// Run `change` on the index while holding the cross-process lock, and write it back.
    /// Throws, having changed nothing, when the index cannot be read or written.
    private func mutate(_ change: (inout [OutboxOperation]) throws -> Void) throws {
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        if descriptor >= 0 { flock(descriptor, LOCK_EX) }
        defer { if descriptor >= 0 { flock(descriptor, LOCK_UN); close(descriptor) } }
        cachedStamp = nil
        var current = try readIndex()
        try change(&current)
        do {
            try JSONEncoder().encode(current).write(to: indexURL, options: .atomic)
        } catch {
            cachedStamp = nil
            throw OutboxError.index(reason: error.localizedDescription)
        }
        cached = current
        cachedStamp = (try? FileManager.default.attributesOfItem(atPath: indexURL.path))?[.modificationDate] as? Date
    }

    /// Queue a write. The content is stored first and the write is listed only once it
    /// is: a write is never queued without what it carries. Throws `notSaved` when either
    /// cannot be stored, and then nothing is queued.
    @discardableResult
    func enqueue(
        repoKey: String, kind: OutboxOperation.Kind, path: String, message: String, data: Data?, review: [ReviewEdit]? = nil,
        newTask: OutboxOperation.NewTask? = nil
    ) throws -> OutboxOperation {
        let operation = OutboxOperation(
            id: UUID().uuidString, repoKey: repoKey, kind: kind, path: path, message: message,
            createdAt: Date(), state: .pending, note: nil, attempts: 0, review: review, newTask: newTask)
        let blob = directory.appendingPathComponent(operation.blobName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let data { try data.write(to: blob, options: .atomic) }
        } catch {
            throw OutboxError.notSaved(path: path, reason: Self.reason(error))
        }
        do {
            try mutate { current in
                if let newTask, current.contains(where: {
                    $0.repoKey == repoKey && $0.kind == .write
                        && newTask.lanePaths.contains(Self.parentPath(of: $0.path)) && newTask.matches($0.path)
                }) {
                    throw AgentBoardError("Task \(newTask.cardID) is already queued. Try adding this task again.")
                }
                current.append(operation)
            }
        } catch {
            try? FileManager.default.removeItem(at: blob)
            if error is AgentBoardError { throw error }
            throw OutboxError.notSaved(path: path, reason: Self.reason(error))
        }
        return operation
    }

    /// Give a refused write another go.
    public func retry(_ id: String) throws {
        try mutate { operations in
            if let index = operations.firstIndex(where: { $0.id == id }) {
                operations[index].state = .pending
                operations[index].note = nil
            }
        }
    }

    /// Drop a write without sending it. Its content goes only once it is off the list.
    public func discard(_ id: String) throws {
        var discarded: Set<String> = [id]
        try mutate { operations in
            if let operation = operations.first(where: { $0.id == id }), let task = operation.newTask {
                discarded.formUnion(operations.filter { $0.repoKey == operation.repoKey && task.includes($0.path) }.map(\.id))
            }
            operations.removeAll { discarded.contains($0.id) }
        }
        // What is left of a blob that cannot be removed is an unused file, nothing more.
        for id in discarded { try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).blob")) }
    }

    /// Writes that went out: off the list, and into the receipts.
    private func finish(_ operations: [OutboxOperation], note: String?) throws {
        let ids = Set(operations.map(\.id))
        try mutate { $0.removeAll { ids.contains($0.id) } }
        for id in ids { try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).blob")) }
        var sent = receipts()
        for (offset, operation) in operations.enumerated() {
            sent.insert(OutboxReceipt(id: operation.id, message: operation.message, path: operation.path, sentAt: Date(),
                                      note: offset == operations.count - 1 ? note : nil), at: 0)
        }
        // The receipts are a history for the activity list: the writes they describe have
        // gone out, so a history that cannot be saved loses nothing.
        if let data = try? JSONEncoder().encode(Array(sent.prefix(40))) { try? data.write(to: receiptsURL, options: .atomic) }
    }

    private func update(_ ids: Set<String>, _ change: (inout OutboxOperation) -> Void) throws {
        try mutate { operations in
            for index in operations.indices where ids.contains(operations[index].id) { change(&operations[index]) }
        }
    }

    // MARK: Sending

    /// Send what is waiting, oldest first. One flush runs at a time, across processes.
    /// A connection failure stops the run and leaves everything waiting; a refusal marks
    /// that write failed and holds back later writes to the same file. Writes to a review
    /// request are the exception: they are merged onto the server's copy, so they are sent
    /// together (folded) and never wait behind a refused one. When the list itself cannot be
    /// updated the run stops, leaving every write where it is.
    /// Returns how many writes went out.
    @discardableResult
    func flush(
        resolve: @Sendable (String) async -> (any BoardWritable)?,
        changed: @Sendable () async -> Void,
        onHost: @Sendable (_ repoKey: String, _ path: String) async -> Bool = { _, _ in false }
    ) async -> Int {
        guard !isFlushing else { return 0 }
        let descriptor = open(flushLockURL.path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if descriptor >= 0 { close(descriptor) }
            return 0
        }
        isFlushing = true
        defer { isFlushing = false; flock(descriptor, LOCK_UN); close(descriptor) }

        // Anything still marked as sending was cut off by a process ending: send it again.
        do {
            try mutate { operations in
                for index in operations.indices where operations[index].state == .sending { operations[index].state = .pending }
            }
        } catch {
            return 0
        }
        var sent = 0
        var skipped: Set<String> = []
        var sendIndividually: Set<String> = []
        var taskListings: [String: Set<String>] = [:]
        do {
            while true {
                let current = operations()
                let blocked = Set(current.filter { $0.state == .failed && !$0.mergesReview }.map(\.fileKey))
                let refusedTasks = current.filter { $0.state == .failed && $0.newTask != nil }
                func isBlocked(_ item: OutboxOperation) -> Bool {
                    blocked.contains(item.fileKey) || refusedTasks.contains { failed in
                        guard failed.repoKey == item.repoKey, let task = failed.newTask else { return false }
                        return task.includes(item.path)
                    }
                }
                guard let next = current.first(where: {
                    $0.state == .pending && !skipped.contains($0.id) && !isBlocked($0)
                }) else { break }
                guard let source = await resolve(next.repoKey) else {
                    try update([next.id]) { $0.note = "Waiting until you are signed in." }
                    skipped.insert(next.id)
                    continue
                }
                // Every waiting write to the same review request goes out as one.
                var batch = next.mergesReview
                    ? current.filter { $0.state == .pending && $0.fileKey == next.fileKey && $0.mergesReview && !skipped.contains($0.id) }
                    : [next]
                // The changes waiting for one repository go out as one commit: every write
                // and delete in a row, in order, each file in its final state (three edits of
                // a card are one write of its last version). A new task, a review request, a
                // file that is not text, or a delete of a file written earlier in the same
                // run ends the batch; what follows goes in the next one.
                var files: [String: Data] = [:]
                var deletes: Set<String> = []
                var batched = false
                if !next.mergesReview, next.newTask == nil, source is any BatchWritable, !sendIndividually.contains(next.id) {
                    var candidates: [OutboxOperation] = []
                    var bytes = 0
                    scan: for item in current.drop(while: { $0.id != next.id }).prefix(100) {
                        guard item.repoKey == next.repoKey, item.state == .pending, !item.mergesReview, item.newTask == nil,
                              !isBlocked(item), !skipped.contains(item.id), !sendIndividually.contains(item.id) else { break }
                        switch item.kind {
                        case .write:
                            guard let data = data(for: item), String(data: data, encoding: .utf8) != nil,
                                  bytes + data.count <= 750_000 else { break scan }
                            bytes += data.count - (files[item.path]?.count ?? 0)
                            files[item.path] = data
                            deletes.remove(item.path)
                        case .delete:
                            // A file written earlier in this batch and then deleted (a card
                            // moved twice) is deleted only when the host has it; else the
                            // delete waits for the next batch, after the write.
                            if files[item.path] != nil {
                                guard await onHost(item.repoKey, item.path) else { break scan }
                                files[item.path] = nil
                            }
                            deletes.insert(item.path)
                        }
                        candidates.append(item)
                    }
                    if candidates.count >= 2 {
                        batch = candidates
                        batched = true
                    } else {
                        files.removeAll()
                        deletes.removeAll()
                    }
                }
                var edits: [ReviewEdit] = []
                if next.mergesReview {
                    let unreadable = batch.filter { reviewEdits(for: $0) == nil }
                    if !unreadable.isEmpty {
                        try update(Set(unreadable.map(\.id))) {
                            $0.state = .failed
                            $0.attempts += 1
                            $0.note = OutboxError.contentMissing(path: $0.path).errorDescription
                        }
                        batch.removeAll { item in unreadable.contains { $0.id == item.id } }
                        await changed()
                        if batch.isEmpty { continue }
                    }
                    edits = batch.flatMap { reviewEdits(for: $0) ?? [] }
                }
                let ids = Set(batch.map(\.id))
                try update(ids) { $0.state = .sending; $0.note = nil }
                await changed()
                do {
                    var note: String?
                    if next.mergesReview {
                        note = Self.receiptNote(try await Self.sendReview(path: next.path, edits: edits, message: next.message, to: source))
                    } else if batched, let writer = source as? any BatchWritable {
                        if try await !writer.commitChanges(writes: files, deletes: deletes.sorted(), message: Self.combinedMessage(batch)) {
                            try update(ids) { $0.state = .pending }
                            sendIndividually.formUnion(ids)
                            continue
                        }
                    } else {
                        switch next.kind {
                        case .write:
                            guard let data = data(for: next) else { throw OutboxError.contentMissing(path: next.path) }
                            if let task = next.newTask {
                                let key = next.repoKey + "|" + task.lanePaths.sorted().joined(separator: "|")
                                let paths: Set<String>
                                if let known = taskListings[key] { paths = known }
                                else {
                                    paths = try await Self.taskPaths(task, in: source)
                                    taskListings[key] = paths
                                }
                                try await Self.sendNewTask(next, task: task, data: data, paths: paths, to: source)
                            } else {
                                try await source.writeData(path: next.path, data: data, message: next.message)
                            }
                        case .delete:
                            try await source.delete(path: next.path, message: next.message)
                        }
                    }
                    for key in Array(taskListings.keys) where key.hasPrefix(next.repoKey + "|") {
                        for item in batch {
                            if item.kind == .write { taskListings[key]?.insert(item.path) }
                            else { taskListings[key]?.remove(item.path) }
                        }
                    }
                    try finish(batch, note: note)
                    sent += batch.count
                    await changed()
                } catch let error as OutboxError {
                    guard case .contentMissing = error else { throw error }
                    try update(ids) { $0.state = .failed; $0.attempts += 1; $0.note = error.errorDescription }
                    await changed()
                } catch where Outbox.isConnectivity(error) {
                    try update(ids) { $0.state = .pending; $0.note = "Waiting for a connection." }
                    await changed()
                    if let providerError = error as? GitPontError,
                       case .rateLimited(let resetAt, let retryAfter) = providerError {
                        let retryReset = retryAfter.map { Date().addingTimeInterval($0) }
                        let reset = max(resetAt ?? .distantPast, retryReset ?? .distantPast)
                        blockedUntil = reset == .distantPast ? Date().addingTimeInterval(60) : reset
                    }
                    break
                } catch {
                    if batched {
                        // Isolate a refused write to the affected file. Other files in
                        // the queue still use their normal conflict and retry behavior.
                        try update(ids) { $0.state = .pending }
                        sendIndividually.formUnion(ids)
                        continue
                    }
                    try update(ids) {
                        $0.state = .failed
                        $0.attempts += 1
                        $0.note = Self.refusal(error, for: $0)
                    }
                    await changed()
                }
            }
        } catch {
            // The list could not be updated (the disk is full, say). Everything stays queued
            // as it is on disk and goes out on a later run.
        }
        await changed()
        return sent
    }

    /// The message of a batch: one change's own message when every change in it says the
    /// same ("Update GKT-7" made four times), else what was done to which card, the first
    /// two named ("Tasks: move GKT-3, update GKT-7 (+3)"), with every message below.
    static func combinedMessage(_ batch: [OutboxOperation]) -> String {
        var messages: [String] = []
        for operation in batch {
            let line = operation.message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? operation.message
            if !messages.contains(line) { messages.append(line) }
        }
        guard messages.count > 1 else { return messages.first ?? "Update tasks" }
        var actions: [String] = []
        for operation in batch {
            let line = operation.message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? operation.message
            let verb = line.split(separator: " ").first.map { $0.lowercased() } ?? "update"
            let subject = line.range(of: #"\b[A-Z][A-Z0-9]*-\d+\b"#, options: .regularExpression).map { String(line[$0]) }
                ?? operation.path.split(separator: "/").last.map { String($0).replacingOccurrences(of: ".md", with: "") }
                ?? operation.path
            // Moving a card is a write and a delete with one message: one action.
            let action = "\(verb) \(subject)"
            if !actions.contains(action) { actions.append(action) }
        }
        let shown = actions.prefix(2).joined(separator: ", ")
        let subject = "Tasks: " + shown + (actions.count > 2 ? " (+\(actions.count - 2))" : "")
        return subject + "\n\n" + messages.joined(separator: "\n")
    }

    /// Batch commits can replace files, so keep creates on the conditional write path.
    /// The board-wide ID check is shared by all calendar tasks in this flush.
    private static func sendNewTask(
        _ operation: OutboxOperation, task: OutboxOperation.NewTask, data: Data, paths: Set<String>, to source: any BoardWritable
    ) async throws {
        let conflict = AgentBoardError("Task \(task.cardID) already exists on the server. Copy your queued task from Show What It Was, then discard the queued change and create it again.")
        let matches = paths.filter { task.lanePaths.contains(parentPath(of: $0)) && task.matches($0) }
        if !matches.isEmpty {
            if matches == [operation.path], try await source.readData(operation.path) == data { return }
            throw conflict
        }
        if let versioned = versioned(source), let text = String(data: data, encoding: .utf8) {
            do {
                try await versioned.write(path: operation.path, text: text, ifVersion: nil, message: operation.message)
            } catch is SourceConflictError {
                if try await source.readData(operation.path) != data { throw conflict }
            }
        } else {
            try await source.writeData(path: operation.path, data: data, message: operation.message)
        }
    }

    fileprivate static func parentPath(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    private static func taskPaths(_ task: OutboxOperation.NewTask, in source: any BoardWritable) async throws -> Set<String> {
        let lanes = task.lanePaths
        if let tree = source as? any TreeListingSource, let files = await tree.listFiles(under: task.boardFolder) {
            return Set(files.filter { $0.kind == .file && lanes.contains(parentPath(of: $0.path)) }.map(\.path))
        }
        return try await withThrowingTaskGroup(of: [String].self) { group in
            for lane in lanes {
                group.addTask {
                    do { return try await source.list(lane).filter { $0.kind == .file }.map(\.path) }
                    catch let error as BoardSourceError where error.isNotFound { return [] }
                }
            }
            var paths: Set<String> = []
            for try await files in group { paths.formUnion(files) }
            return paths
        }
    }

    /// Apply review edits onto the request as it is on the server now and write the result,
    /// compare-and-swap where the source can: an edit made by someone else in between is
    /// read again and the edits re-applied, never overwritten. Nothing is written when the
    /// server already has everything.
    static func sendReview(path: String, edits: [ReviewEdit], message: String, to source: any BoardWritable) async throws -> ReviewMerge {
        if let versioned = versioned(source) {
            var attempt = 0
            while true {
                let (text, version) = try await versioned.readVersioned(path)
                let merge = try Review.merge(text, edits: edits)
                guard !merge.applied.isEmpty else { return merge }
                do {
                    try await versioned.write(path: path, text: merge.text, ifVersion: version, message: message)
                    return merge
                } catch is SourceConflictError where attempt < 3 {
                    attempt += 1
                }
            }
        }
        let merge = try Review.merge(try await source.readText(path), edits: edits)
        if !merge.applied.isEmpty { try await source.write(path: path, text: merge.text, message: message) }
        return merge
    }

    /// The compare-and-swap side of a source, also through the bucket layer: a review
    /// request is text and always lives in the repository itself.
    static func versioned(_ source: any BoardWritable) -> (any VersionedBoardSource)? {
        if let versioned = source as? any VersionedBoardSource { return versioned }
        if let bucket = source as? BucketSource { return bucket.base as? any VersionedBoardSource }
        return nil
    }

    static func receiptNote(_ merge: ReviewMerge) -> String? {
        var parts: [String] = []
        if merge.applied.isEmpty { parts.append("The server already had these changes.") }
        if !merge.superseded.isEmpty {
            parts.append("Left out because the server has something newer: " + merge.superseded.map(\.summary).joined(separator: ", ") + ".")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// What a refused write says in the activity list, with what can be done about it.
    static func refusal(_ error: Error, for operation: OutboxOperation) -> String {
        if (error as? BoardSourceError)?.isConflict == true || error is SourceConflictError {
            return "\(operation.path) changed on the server while this change was on its way. "
                + "Retry sends your version and replaces what is on the server; Discard keeps the server's. "
                + "Use Show What It Was to copy your version first."
        }
        return error.localizedDescription
    }

    private static func reason(_ error: Error) -> String {
        if let error = error as? OutboxError, case .index(let reason) = error { return reason }
        let code = (error as NSError).code
        if (error as NSError).domain == NSCocoaErrorDomain, code == NSFileWriteOutOfSpaceError { return "the disk is full" }
        if let posix = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain, posix.code == Int(ENOSPC) {
            return "the disk is full"
        }
        return error.localizedDescription
    }

    /// Whether an error means "try again later" rather than "this was refused".
    static func isConnectivity(_ error: Error) -> Bool {
        if let error = error as? URLError {
            return [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost,
                    .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff, .secureConnectionFailed]
                .contains(error.code)
        }
        if let error = error as? GitPontError {
            switch error {
            case .rateLimited, .providerUnavailable: return true
            default: return false
            }
        }
        return false
    }
}

/// The last copy of what was read from a source: what the board renders from at launch and
/// offline. It lives in the local store (`TaskStore`), which also indexes the cards in it.
/// Copies kept by earlier versions, one file per hashed key in `legacyDirectory`, are read
/// once when the store has none and moved into it.
struct ReadCache: Sendable {
    let store: TaskStore
    let legacyDirectory: URL?

    /// A store of its own in `directory` (tests, and any caller without a shared store).
    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.init(store: TaskStore(url: directory.appendingPathComponent("tasks.sqlite")), legacyDirectory: directory)
    }

    init(store: TaskStore, legacyDirectory: URL?) {
        self.store = store
        self.legacyDirectory = legacyDirectory
    }

    private func legacy(_ key: String) -> Data? {
        guard let legacyDirectory else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = legacyDirectory.appendingPathComponent(digest)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return data
    }

    /// A copy for reading offline. It holds nothing that is not on the server, so a copy
    /// that cannot be stored (a full disk) only means an older copy, or none, offline.
    func storeFile(_ data: Data, repo: String, path: String) async { await store.storeFile(repo: repo, path: path, data: data) }
    func removeFile(repo: String, path: String) async { await store.removeFile(repo: repo, path: path) }

    func file(repo: String, path: String) async -> Data? {
        if let data = await store.file(repo: repo, path: path) { return data }
        guard let data = legacy("text|\(repo)|\(path)") else { return nil }
        await store.storeFile(repo: repo, path: path, data: data)
        return data
    }

    private struct LegacyEntry: Codable { let name: String; let path: String; let isDirectory: Bool }

    func storeListing(_ entries: [BoardFileEntry], repo: String, directory: String, keeping: Set<String> = []) async {
        await store.storeListing(repo: repo, directory: directory, entries: entries, keeping: keeping)
    }

    func listing(repo: String, directory: String) async -> [BoardFileEntry]? {
        if let entries = await store.listing(repo: repo, directory: directory) { return entries }
        guard let data = legacy("list|\(repo)|\(directory)"),
              let raw = try? JSONDecoder().decode([LegacyEntry].self, from: data) else { return nil }
        let entries = raw.map { BoardFileEntry(name: $0.name, path: $0.path, kind: $0.isDirectory ? .directory : .file) }
        await store.storeListing(repo: repo, directory: directory, entries: entries)
        return entries
    }
}

/// What the store last had of a repository, read as if it were the repository: the board
/// shown at launch before anything is asked of the host. It cannot write.
struct StoredSnapshotSource: BoardWritable, BulkTextSource {
    let cache: ReadCache
    let repoKey: String

    func list(_ directory: String) async throws -> [BoardFileEntry] {
        guard let entries = await cache.listing(repo: repoKey, directory: directory) else {
            throw BoardSourceError(message: "\(directory) is not stored on this device.", isNotFound: true)
        }
        return entries
    }

    func readData(_ path: String) async throws -> Data {
        guard let data = await cache.file(repo: repoKey, path: path) else {
            throw BoardSourceError(message: "\(path) is not stored on this device.", isNotFound: true)
        }
        return data
    }

    func readText(_ path: String) async throws -> String {
        guard let text = String(data: try await readData(path), encoding: .utf8) else {
            throw BoardSourceError(message: "\(path) is not a text file.")
        }
        return text
    }

    func readTexts(in directory: String) async -> [String: String]? {
        await cache.store.texts(repo: repoKey, in: directory)
    }

    private func refuse() -> Error { BoardSourceError(message: "The stored copy cannot be changed.") }
    func write(path: String, text: String, message: String) async throws { throw refuse() }
    func writeData(path: String, data: Data, message: String) async throws { throw refuse() }
    func delete(path: String, message: String) async throws { throw refuse() }
}

/// A source whose writes go through the outbox and whose reads include what is still in it.
struct OutboxSource: BatchWritable, BulkTextSource, TreeListingSource, ResolvingWebLinkingSource {
    let base: any BoardWritable
    let outbox: Outbox
    let repoKey: String
    /// The branch the repo is read from, for telling which pushes concern it.
    var branch = ""
    /// False for a source over the stored copy itself: what it reads is not stored again.
    var persistsReads = true
    /// Who makes the changes on this device, for the card history.
    var who: String? = nil
    let cache: ReadCache
    /// Called after a write is saved, to get a flush going.
    let saved: @Sendable () -> Void

    func cachedCardNames(in boardFolder: String, lanes: [Lane]) async -> [String] {
        var names: [String] = []
        for lane in lanes {
            let directory = [boardFolder, lane.folder].filter { !$0.isEmpty }.joined(separator: "/")
            names += (await cache.listing(repo: repoKey, directory: directory) ?? []).filter {
                $0.kind == .file && $0.name.hasSuffix(".md") && $0.name != "README.md" && !$0.name.hasPrefix("00-")
            }.map(\.name)
        }
        return names
    }

    func writeNewTask(path: String, text: String, message: String, task: OutboxOperation.NewTask) async throws {
        try await outbox.enqueue(repoKey: repoKey, kind: .write, path: path, message: message,
                                 data: Data(text.utf8), newTask: task)
        await cache.store.recordLocalWrite(repo: repoKey, path: path, data: Data(text.utf8), who: who)
        saved()
    }

    /// The unsent write that decides what each path holds: the last one per path.
    private func waiting() async -> [OutboxOperation] {
        var result: [OutboxOperation] = []
        for operation in await outbox.operations() where operation.repoKey == repoKey {
            result.removeAll { $0.path == operation.path }
            result.append(operation)
        }
        return result
    }

    func list(_ directory: String) async throws -> [BoardFileEntry] {
        let prefix = directory.isEmpty ? "" : directory + "/"
        let inside = await waiting().filter { $0.path.hasPrefix(prefix) }
        var entries: [BoardFileEntry]
        do {
            entries = try await base.list(directory)
            if persistsReads {
                await cache.storeListing(entries, repo: repoKey, directory: directory, keeping: Set(inside.map(\.path)))
            }
        } catch {
            // No connection: the last listing. A folder that only exists in the outbox so
            // far (a new card's attachments) has no listing at all yet.
            if Outbox.isConnectivity(error), let known = await cache.listing(repo: repoKey, directory: directory) {
                entries = known
            } else if inside.contains(where: { $0.kind == .write }) {
                entries = []
            } else {
                throw error
            }
        }
        for item in inside {
            let rest = String(item.path.dropFirst(prefix.count))
            guard !rest.isEmpty else { continue }
            if let slash = rest.firstIndex(of: "/") {
                let name = String(rest[..<slash])
                if item.kind == .write, !entries.contains(where: { $0.name == name }) {
                    entries.append(BoardFileEntry(name: name, path: prefix + name, kind: .directory))
                }
            } else {
                entries.removeAll { $0.name == rest }
                if item.kind == .write { entries.append(BoardFileEntry(name: rest, path: item.path, kind: .file)) }
            }
        }
        return entries
    }

    /// The unsent content of a path, if a write (or a delete) for it is waiting.
    ///
    /// For a review request the server's copy is read and what is queued applied onto it,
    /// so an answer the reviewer gave on another device, or a round the agent added, shows
    /// with the queued edits instead of being hidden behind an older copy. Without a server
    /// copy (no connection and none kept) the last queued copy is used.
    private func unsent(_ path: String) async throws -> Data? {
        let queued = await outbox.operations().filter { $0.repoKey == repoKey && $0.path == path }
        guard let item = queued.last else { return nil }
        if queued.allSatisfy(\.mergesReview) {
            var edits: [ReviewEdit] = []
            for operation in queued { edits += await outbox.reviewEdits(for: operation) ?? [] }
            do {
                let server = try await baseText(path)
                return Data(try Review.merge(server, edits: edits).text.utf8)
            } catch {
                // No server copy to apply them to: the last copy queued, when there is one.
                for operation in queued.reversed() {
                    if let data = await outbox.data(for: operation) { return data }
                }
                throw error
            }
        }
        guard item.kind == .write else { throw BoardSourceError(message: "\(path) was deleted.") }
        // A write that has no content on this device changes nothing until it is discarded.
        guard let data = await outbox.data(for: item) else { return nil }
        return data
    }

    /// The server's text of a path, or the last copy read when there is no connection.
    private func baseText(_ path: String) async throws -> String {
        do {
            let text = try await base.readText(path)
            if persistsReads { await cache.storeFile(Data(text.utf8), repo: repoKey, path: path) }
            return text
        } catch where Outbox.isConnectivity(error) {
            guard let data = await cache.file(repo: repoKey, path: path), let text = String(data: data, encoding: .utf8) else { throw error }
            return text
        }
    }

    func readData(_ path: String) async throws -> Data {
        if let data = try await unsent(path) { return data }
        return try await base.readData(path)
    }

    func readText(_ path: String) async throws -> String {
        if let data = try await unsent(path) {
            guard let text = String(data: data, encoding: .utf8) else { throw BoardSourceError(message: "\(path) is not a text file.") }
            return text
        }
        return try await baseText(path)
    }

    /// The folder's texts in one round trip when the provider can, kept for offline use.
    /// Paths with an unsent write are left out, so they are read through `readText`.
    func readTexts(in directory: String) async -> [String: String]? {
        guard let bulk = base as? any BulkTextSource, var texts = await bulk.readTexts(in: directory) else { return nil }
        let prefix = directory.isEmpty ? "" : directory + "/"
        let pending = await waiting().filter { $0.path.hasPrefix(prefix) }
        if persistsReads {
            for (name, text) in texts where !pending.contains(where: { $0.path == prefix + name }) {
                await cache.storeFile(Data(text.utf8), repo: repoKey, path: prefix + name)
            }
        }
        for item in pending { texts[String(item.path.dropFirst(prefix.count))] = nil }
        return texts
    }

    func webURL(forPath path: String) -> URL? { (base as? any WebLinkingSource)?.webURL(forPath: path) }

    func resolvedWebURL(forPath path: String) async -> URL? {
        if let resolving = base as? any ResolvingWebLinkingSource { return await resolving.resolvedWebURL(forPath: path) }
        return webURL(forPath: path)
    }

    var prefersTreeForBoard: Bool { false }

    func listFiles(under directory: String) async -> [BoardFileEntry]? {
        guard await waiting().isEmpty else { return nil }
        return await (base as? any TreeListingSource)?.listFiles(under: directory)
    }

    /// Several files in one commit, sent now and not queued: a queue entry is one file.
    /// False when the provider cannot, or when one of the files still has an unsent
    /// change that would overwrite this one later; the caller then writes them singly.
    func writeTexts(_ texts: [String: String], message: String) async throws -> Bool {
        try await writeFiles(texts.mapValues { Data($0.utf8) }, message: message)
    }

    func writeFiles(_ files: [String: Data], message: String) async throws -> Bool {
        guard let batch = base as? any BatchWritable else { return false }
        for item in await waiting() where files[item.path] != nil { return false }
        guard try await batch.writeFiles(files, message: message) else { return false }
        for (path, data) in files where String(data: data, encoding: .utf8) != nil {
            await cache.store.recordLocalWrite(repo: repoKey, path: path, data: data, who: who)
            await cache.storeFile(data, repo: repoKey, path: path)
        }
        return true
    }

    func deleteFiles(_ paths: [String], message: String) async throws -> Bool {
        guard let batch = base as? any BatchWritable else { return false }
        let pending = await waiting()
        guard !pending.contains(where: { paths.contains($0.path) }) else { return false }
        guard try await batch.deleteFiles(paths, message: message) else { return false }
        for path in paths { await cache.removeFile(repo: repoKey, path: path) }
        return true
    }

    func write(path: String, text: String, message: String) async throws {
        try await writeData(path: path, data: Data(text.utf8), message: message)
    }

    func writeData(path: String, data: Data, message: String) async throws {
        try await outbox.enqueue(repoKey: repoKey, kind: .write, path: path, message: message, data: data)
        await cache.store.recordLocalWrite(repo: repoKey, path: path, data: data, who: who)
        saved()
    }

    func delete(path: String, message: String) async throws {
        try await outbox.enqueue(repoKey: repoKey, kind: .delete, path: path, message: message, data: nil)
        await cache.store.recordLocalWrite(repo: repoKey, path: path, data: nil, who: who)
        saved()
    }
}

extension OutboxSource: ReviewEditingSource {
    /// Queue a reviewer's change to a review request: the edits, which are what is sent,
    /// and the file as it looks with them, which is what reads show until then.
    func writeReview(path: String, text: String, edits: [ReviewEdit], message: String) async throws {
        try await outbox.enqueue(repoKey: repoKey, kind: .write, path: path, message: message, data: Data(text.utf8), review: edits)
        saved()
    }
}

/// A source that keeps a reviewer's edits apart from the file they produce, so they can
/// be applied again onto a newer copy of it (the outbox).
protocol ReviewEditingSource: BoardWritable {
    func writeReview(path: String, text: String, edits: [ReviewEdit], message: String) async throws
}

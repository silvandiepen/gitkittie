import CryptoKit
import Foundation
import Observation
import SwiftUI

// Moving an idle agent session, with its work in progress, to another host.
//
// The two hosts never talk to each other, so this device relays: the source host packs the branch (a git bundle),
// the uncommitted and untracked files (as two throw-away commits inside that bundle) and the agent's conversation;
// this device downloads the package from it and uploads it to the target host, which creates a worktree, applies the
// changes, puts the conversation where the agent will look for it and starts the agent with resume. The source
// session is not touched until the person chooses to end it.

/// Where a moved session went, reported by the host it was moved away from. Older hosts send none.
struct TerminalMovedTo: Codable, Hashable {
    let host: String
    let reference: String?
    let at: Double?
}

struct TerminalMoveWork: Decodable, Hashable {
    let staged: Int
    let unstaged: Int
    let untracked: Int

    var isEmpty: Bool { staged + unstaged + untracked == 0 }

    var label: String {
        guard !isEmpty else { return "No uncommitted changes" }
        var parts: [String] = []
        if staged > 0 { parts.append("\(staged) staged") }
        if unstaged > 0 { parts.append("\(unstaged) changed") }
        if untracked > 0 { parts.append("\(untracked) new") }
        return parts.joined(separator: ", ") + (staged + unstaged + untracked == 1 ? " file" : " files")
    }
}

/// What the source host packed. `manifest` is kept as the JSON the host produced and handed to the target unchanged.
struct TerminalMovePacked {
    let transfer: String
    let size: Int
    let sha256: String
    let manifest: Any
    let tool: String
    let branch: String?
    let base: String?
    let work: TerminalMoveWork
    let account: String

    init(_ data: Data) throws {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let transfer = root["transfer"] as? String, let size = root["size"] as? Int,
              let sha256 = root["sha256"] as? String, let manifest = root["manifest"] as? [String: Any],
              let session = manifest["session"] as? [String: Any], let tool = session["tool"] as? String,
              let account = session["account"] as? String,
              let repo = manifest["repo"] as? [String: Any], let wip = manifest["wip"] as? [String: Any] else {
            throw TerminalHostError.detail("The host sent a package this app does not understand.")
        }
        self.transfer = transfer
        self.size = size
        self.sha256 = sha256
        self.manifest = manifest
        self.tool = tool
        self.account = account
        branch = repo["branch"] as? String
        base = repo["base"] as? String
        work = TerminalMoveWork(staged: wip["staged"] as? Int ?? 0, unstaged: wip["unstaged"] as? Int ?? 0,
                                untracked: wip["untracked"] as? Int ?? 0)
    }
}

struct TerminalMoveInspection: Decodable {
    struct Candidate: Decodable, Identifiable, Hashable {
        let path: String
        let name: String
        let branch: String?
        let has_base: Bool
        var id: String { path }
    }

    struct Account: Decodable {
        let requested: String
        let available: Bool
        let choices: [TerminalAgentAccount]
    }

    let tool_installed: Bool
    let candidates: [Candidate]
    let account: Account
    let worktree_root: String
    let host_name: String
    let can_start: Bool
}

struct TerminalMoveUnpacked: Decodable {
    let branch: String
    let path: String
    let host_name: String
    let notes: [String]
    let wip: TerminalMoveWork
}

struct TerminalMoveStarted: Decodable {
    let branch: String
    let path: String
    let host_name: String
    let notes: [String]
    let wip: TerminalMoveWork
    let session: TerminalSession
}

// MARK: - Requests

extension TerminalHTTP {
    private static func moveRequest(_ route: String, on host: TerminalHost, method: String = "POST", body: Data? = nil,
                                    timeout: TimeInterval = 60) throws -> URLRequest {
        var request = try request(host.endpoint("session-move/" + route), hostID: host.id)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout
        if body != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static func moveFailure(_ data: Data, _ status: Int) -> Error {
        if let text = String(data: data, encoding: .utf8), !text.isEmpty, text.count < 600, !text.hasPrefix("<") {
            return TerminalHostError.detail(text)
        }
        return TerminalHostError.http(status)
    }

    private static func moveJSON(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value)
    }

    static func movePack(_ session: TerminalSession, on host: TerminalHost, full: Bool) async throws -> TerminalMovePacked {
        let body = try moveJSON(["socket": session.socket, "id": session.id, "generation": session.generation, "full": full])
        let (data, status) = try await send(try moveRequest("pack", on: host, body: body, timeout: 600), on: host)
        guard status == 200 else { throw moveFailure(data, status) }
        return try TerminalMovePacked(data)
    }

    static func moveDownload(_ transfer: String, on host: TerminalHost) async throws -> Data {
        let (data, status) = try await send(try moveRequest("\(transfer)/package", on: host, method: "GET", timeout: 600), on: host)
        guard status == 200 else { throw moveFailure(data, status) }
        return data
    }

    static func moveInspect(manifest: Any, folder: String?, on host: TerminalHost) async throws -> TerminalMoveInspection {
        var body: [String: Any] = ["manifest": manifest]
        if let folder { body["folder"] = folder }
        let (data, status) = try await send(try moveRequest("inspect", on: host, body: try moveJSON(body), timeout: 120), on: host)
        guard status == 200 else { throw moveFailure(data, status) }
        return try JSONDecoder().decode(TerminalMoveInspection.self, from: data)
    }

    static func moveUpload(_ package: Data, transfer: String, sha256: String, on host: TerminalHost) async throws {
        var request = try moveRequest("\(transfer)/package", on: host, method: "PUT", body: package, timeout: 600)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(sha256, forHTTPHeaderField: "X-Package-SHA256")
        let (data, status) = try await send(request, on: host)
        guard status == 200 else { throw moveFailure(data, status) }
    }

    static func moveUnpack(_ transfer: String, folder: String, account: String?, on host: TerminalHost) async throws -> TerminalMoveUnpacked {
        var body: [String: Any] = ["folder": folder]
        if let account { body["account"] = account }
        let (data, status) = try await send(try moveRequest("\(transfer)/unpack", on: host, body: try moveJSON(body), timeout: 600), on: host)
        guard status == 200 else { throw moveFailure(data, status) }
        return try JSONDecoder().decode(TerminalMoveUnpacked.self, from: data)
    }

    static func moveStart(_ transfer: String, requestID: UUID, on host: TerminalHost) async throws -> TerminalMoveStarted {
        let body = try moveJSON(["request_id": requestID.uuidString.lowercased()])
        let (data, status) = try await send(try moveRequest("\(transfer)/start", on: host, body: body, timeout: 90), on: host)
        guard status == 200 else { throw moveFailure(data, status) }
        return try JSONDecoder().decode(TerminalMoveStarted.self, from: data)
    }

    /// Tell the source host where the session went, so it shows "Moved to …". Nothing on the source session changes.
    static func moveFinish(_ transfer: String, session: TerminalSession, targetName: String, reference: String?,
                           on host: TerminalHost) async throws {
        var body: [String: Any] = ["host": targetName,
                                   "session": ["socket": session.socket, "id": session.id, "generation": session.generation]]
        if let reference { body["reference"] = reference }
        let (data, status) = try await send(try moveRequest("\(transfer)/finish", on: host, body: try moveJSON(body)), on: host)
        guard status == 200 else { throw moveFailure(data, status) }
    }

    /// Drops a transfer; on a target that has not started the session it also removes the worktree it unpacked.
    static func moveAbort(_ transfer: String, on host: TerminalHost) async {
        guard let request = try? moveRequest("\(transfer)/abort", on: host, body: Data("{}".utf8), timeout: 60) else { return }
        _ = try? await send(request, on: host)
    }
}

// MARK: - Who can take the session

struct TerminalMoveTarget: Identifiable {
    let host: TerminalHost
    /// Why this host cannot take the session, or nil when it can.
    let reason: String?
    var id: UUID { host.id }
}

extension TerminalSession {
    /// A session this device may offer to move: a Claude Code or Codex session in a git repository, shown by a host that
    /// can move sessions. The host makes the final decision (idle prompt, no pending approval, no submodules).
    /// The same, judged by the feature flags the host reported for the agent when this device has them.
    func offersMove(options: TerminalAgentOption?) -> Bool {
        guard !isLogin, !isNativeITerm, job_id == nil, branch != nil, let name = agentActivity?.name else { return false }
        return (options?.capabilities ?? name.builtinCapabilities).move
    }

    /// Why moving is not possible right now, from what this device already knows. nil: nothing known against it.
    var moveBlocker: String? {
        if pending_approval != nil { return "The agent is waiting for a permission answer." }
        switch agentActivity?.state {
        case .running: return "The agent is working."
        case .waitingForInput, .needsAttention: return "The agent is waiting for an answer."
        default: break
        }
        if (subagents_working ?? 0) > 0 { return "Subagents are still working." }
        return nil
    }
}

// MARK: - The run

@MainActor @Observable final class TerminalMoveRun {
    enum Step: Int, CaseIterable, Identifiable {
        case packing, sending, unpacking, starting
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .packing: "Packing"
            case .sending: "Sending"
            case .unpacking: "Unpacking"
            case .starting: "Starting"
            }
        }
    }

    enum StepState: Equatable {
        case waiting, running, done, failed(String)
    }

    enum Phase: Equatable {
        case choosing, running, needsRepository, needsAccount, finished, failed
    }

    private(set) var phase: Phase = .choosing
    private(set) var steps: [Step: StepState] = Dictionary(uniqueKeysWithValues: Step.allCases.map { ($0, .waiting) })
    /// A line under the running step: what it is doing right now.
    private(set) var detail: String?
    private(set) var candidates: [TerminalMoveInspection.Candidate] = []
    private(set) var repositoryProblem: String?
    private(set) var accountChoices: [TerminalAgentAccount] = []
    private(set) var requestedAccount: String?
    private(set) var started: TerminalMoveStarted?
    private(set) var notes: [String] = []
    private(set) var canCancel = true

    private var task: Task<Void, Never>?
    private var transfer: String?
    private var source: TerminalHost?
    private var target: TerminalHost?
    private var repositoryAnswer: CheckedContinuation<String?, Never>?
    private var accountAnswer: CheckedContinuation<String?, Never>?
    private var requestID = UUID()

    private struct Stop: Error {}

    func begin(session: TerminalSession, source: TerminalHost, target: TerminalHost,
               moved: @escaping (TerminalSession, TerminalMovedTo) -> Void) {
        guard phase == .choosing || phase == .failed else { return }
        self.source = source
        self.target = target
        steps = Dictionary(uniqueKeysWithValues: Step.allCases.map { ($0, .waiting) })
        phase = .running
        detail = nil
        notes = []
        started = nil
        canCancel = true
        requestID = UUID()
        task = Task { await run(session: session, source: source, target: target, moved: moved) }
    }

    func chooseRepository(_ path: String?) {
        repositoryAnswer?.resume(returning: path)
        repositoryAnswer = nil
    }

    func chooseAccount(_ id: String?) {
        accountAnswer?.resume(returning: id)
        accountAnswer = nil
    }

    /// Stops the move before the target starts the session and removes what was made on either host.
    func cancel() {
        guard canCancel, phase != .finished else { return }
        task?.cancel()
        repositoryAnswer?.resume(returning: nil)
        accountAnswer?.resume(returning: nil)
        repositoryAnswer = nil
        accountAnswer = nil
        cleanUp()
        phase = .choosing
        detail = nil
    }

    private func cleanUp() {
        guard let transfer, let source, let target else { return }
        self.transfer = nil
        Task.detached {
            await TerminalHTTP.moveAbort(transfer, on: target)
            await TerminalHTTP.moveAbort(transfer, on: source)
        }
    }

    private func set(_ step: Step, _ state: StepState, detail text: String? = nil) {
        steps[step] = state
        if let text { detail = text }
    }

    private func fail(_ step: Step, _ error: Error) {
        if error is Stop || Task.isCancelled { return }
        set(step, .failed(error.localizedDescription))
        phase = .failed
        cleanUp()
    }

    private func run(session: TerminalSession, source: TerminalHost, target: TerminalHost,
                     moved: @escaping (TerminalSession, TerminalMovedTo) -> Void) async {
        var step = Step.packing
        do {
            // Packing: the source builds the package; the target says where the repository is and what it needs.
            set(.packing, .running, detail: "Packing the branch and changes on \(source.name)…")
            var packed = try await TerminalHTTP.movePack(session, on: source, full: false)
            transfer = packed.transfer
            try Task.checkCancellation()
            set(.packing, .running, detail: "Looking for the repository on \(target.name)…")
            var inspection = try await TerminalHTTP.moveInspect(manifest: packed.manifest, folder: nil, on: target)
            guard inspection.tool_installed, inspection.can_start else {
                throw TerminalHostError.detail("\(packed.tool == "codex" ? "Codex" : "Claude Code") cannot be started on \(target.name) by this device.")
            }
            var folder = inspection.candidates.count == 1 ? inspection.candidates[0].path : nil
            while folder == nil {
                candidates = inspection.candidates
                phase = .needsRepository
                detail = nil
                guard let answer = await askRepository() else { throw Stop() }
                phase = .running
                do {
                    let checked = try await TerminalHTTP.moveInspect(manifest: packed.manifest, folder: answer, on: target)
                    if let found = checked.candidates.first {
                        folder = found.path
                        inspection = checked
                    }
                    repositoryProblem = nil
                } catch {
                    repositoryProblem = error.localizedDescription
                }
            }
            let chosen = inspection.candidates.first { $0.path == folder }
            if packed.base != nil, chosen?.has_base == false {
                // The target's clone lacks commits the branch is built on: send the whole branch instead.
                set(.packing, .running, detail: "\(target.name) lacks some commits, so the whole branch is packed…")
                await TerminalHTTP.moveAbort(packed.transfer, on: source)
                packed = try await TerminalHTTP.movePack(session, on: source, full: true)
                transfer = packed.transfer
            }
            var account: String?
            if !inspection.account.available {
                guard !inspection.account.choices.isEmpty else {
                    throw TerminalHostError.detail("No \(packed.tool == "codex" ? "Codex" : "Claude Code") account is signed in on \(target.name).")
                }
                accountChoices = inspection.account.choices
                requestedAccount = packed.account
                phase = .needsAccount
                detail = nil
                guard let answer = await askAccount() else { throw Stop() }
                account = answer
                phase = .running
            }
            set(.packing, .done, detail: nil)

            // Sending: download from the source, upload to the target.
            step = .sending
            set(.sending, .running, detail: "Downloading \(Self.size(packed.size)) from \(source.name)…")
            let data = try await TerminalHTTP.moveDownload(packed.transfer, on: source)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == packed.size, digest == packed.sha256 else {
                throw TerminalHostError.detail("The package changed on its way from \(source.name). Try again.")
            }
            try Task.checkCancellation()
            set(.sending, .running, detail: "Uploading to \(target.name)…")
            try await TerminalHTTP.moveUpload(data, transfer: packed.transfer, sha256: packed.sha256, on: target)
            set(.sending, .done, detail: nil)

            // Unpacking: worktree, commits, uncommitted changes and the conversation, all checked against the source.
            step = .unpacking
            try Task.checkCancellation()
            set(.unpacking, .running, detail: "Creating the worktree and applying the changes on \(target.name)…")
            let unpacked = try await TerminalHTTP.moveUnpack(packed.transfer, folder: folder ?? "", account: account, on: target)
            notes = unpacked.notes
            set(.unpacking, .done, detail: nil)

            // Starting: past this point the move cannot be cancelled.
            step = .starting
            try Task.checkCancellation()
            canCancel = false
            set(.starting, .running, detail: "Starting the agent on \(target.name)…")
            let result = try await TerminalHTTP.moveStart(packed.transfer, requestID: requestID, on: target)
            started = result
            set(.starting, .done, detail: nil)
            let reference = target.reference(to: result.session)
            let movedTo = TerminalMovedTo(host: target.name, reference: reference, at: Date.now.timeIntervalSince1970)
            do {
                try await TerminalHTTP.moveFinish(packed.transfer, session: session, targetName: target.name,
                                                  reference: reference, on: source)
            } catch {
                notes.append("\(source.name) was not told where the session went: \(error.localizedDescription)")
            }
            await TerminalHTTP.moveAbort(packed.transfer, on: target)
            transfer = nil
            phase = .finished
            moved(result.session, movedTo)
        } catch {
            if step == .starting { canCancel = true }
            fail(step, error)
        }
    }

    private func askRepository() async -> String? {
        await withCheckedContinuation { repositoryAnswer = $0 }
    }

    private func askAccount() async -> String? {
        await withCheckedContinuation { accountAnswer = $0 }
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - The sheet

/// What ending the original session came to.
enum MoveEndOutcome {
    case ended
    /// The worktree has changes; removing it needs the person to say so again.
    case needsForce(String)
    case failed(String)
}

struct MoveSessionView: View {
    @Environment(\.dismiss) private var dismiss
    let session: TerminalSession
    let source: TerminalHost
    let targets: [TerminalMoveTarget]
    /// The host the person picked from a menu or the palette.
    let preferred: UUID?
    /// The new session is running: open it in the sidebar and show "Moved to …" on the source session.
    let moved: (TerminalSession, TerminalHost, TerminalMovedTo) -> Void
    /// End the source session; with `removeWorktree` also its worktree (`force`: although it has uncommitted changes).
    let endSource: (_ removeWorktree: Bool, _ force: Bool) async -> MoveEndOutcome
    @State private var run = TerminalMoveRun()
    @State private var chosen: UUID?
    @State private var folderText = ""
    @State private var pickedAccount: String?
    @State private var endingSource = false
    @State private var removeWorktree = false
    @State private var endProblem: String?
    @State private var confirmForce: String?
    @State private var sourceEnded = false

    private var target: TerminalMoveTarget? {
        targets.first { $0.id == chosen && $0.reason == nil } ?? targets.first { $0.reason == nil }
    }

    private var agentName: String { session.agentActivity?.name?.label ?? "Agent" }

    var body: some View {
        TerminalSheet(title: "Move Session") {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    switch run.phase {
                    case .choosing: choosing
                    case .needsRepository: repositoryChoice
                    case .needsAccount: accountChoice
                    case .finished: finished
                    default: EmptyView()
                    }
                    if run.phase != .choosing { stepList }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        } secondary: {
            switch run.phase {
            case .finished:
                EmptyView()
            case .running, .needsRepository, .needsAccount:
                Button("Cancel Move") { run.cancel() }
                    .disabled(!run.canCancel)
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            default:
                Button("Cancel") { dismiss() }
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
        } primary: {
            switch run.phase {
            case .choosing:
                Button("Move", action: begin)
                    .disabled(target == nil || session.moveBlocker != nil)
                    #if os(macOS)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    #endif
                    .accessibilityIdentifier("move-session-button")
            case .failed:
                Button("Try Again", action: begin)
                    #if os(macOS)
                    .buttonStyle(.borderedProminent)
                    #endif
            case .finished:
                Button("Done") { dismiss() }
                    .disabled(endingSource)
                    #if os(macOS)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    #endif
            case .needsRepository:
                Button("Use This Folder") { run.chooseRepository(folderText.trimmingCharacters(in: .whitespaces)) }
                    .disabled(folderText.trimmingCharacters(in: .whitespaces).isEmpty)
                    #if os(macOS)
                    .buttonStyle(.borderedProminent)
                    #endif
            case .needsAccount:
                Button("Continue") { run.chooseAccount(pickedAccount ?? run.accountChoices.first?.id) }
                    #if os(macOS)
                    .buttonStyle(.borderedProminent)
                    #endif
            default:
                EmptyView()
            }
        }
        #if os(macOS)
        .frame(width: 520, height: 520)
        #endif
        .onAppear { if chosen == nil { chosen = preferred } }
        .interactiveDismissDisabled(run.phase == .running || run.phase == .needsRepository || run.phase == .needsAccount)
        .onDisappear { if run.phase != .finished { run.cancel() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(session.name).font(.headline)
            Text([agentName, session.branch].compactMap { $0 }.joined(separator: " · ") + " · on \(source.name)")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var choosing: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let blocker = session.moveBlocker {
                Label(blocker + " Move it when the agent is idle at its prompt.", systemImage: "pause.circle")
                    .font(.callout).foregroundStyle(.orange)
            }
            Text("Move to").font(.subheadline.weight(.semibold))
            ForEach(targets) { item in
                Button {
                    chosen = item.id
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: (target?.id == item.id) ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(item.reason == nil ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.host.name)
                            if let reason = item.reason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(item.reason != nil)
                .opacity(item.reason == nil ? 1 : 0.55)
                .accessibilityIdentifier("move-target-\(item.host.name)")
            }
            if targets.isEmpty {
                Text("No other host is paired with this device.").font(.callout).foregroundStyle(.secondary)
            }
            Text("The branch with its commits, the uncommitted and new files and the conversation are sent to the chosen host, "
                 + "which needs a clone of the same repository. The session here keeps running until you end it. "
                 + "Ignored files, submodules and Git LFS files are not moved.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var repositoryChoice: some View {
        VStack(alignment: .leading, spacing: 10) {
            if run.candidates.isEmpty {
                Text("No clone of this repository was found on \(target?.host.name ?? "the target"). Enter the folder of one. "
                     + "Cloning is not done for you.")
                    .font(.callout)
            } else {
                Text("More than one clone was found on \(target?.host.name ?? "the target"). Choose one or enter another folder.")
                    .font(.callout)
                ForEach(run.candidates) { candidate in
                    Button { folderText = candidate.path } label: {
                        HStack {
                            Image(systemName: folderText == candidate.path ? "largecircle.fill.circle" : "circle")
                            VStack(alignment: .leading) {
                                Text(candidate.name)
                                Text(candidate.path).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            TextField("Folder on \(target?.host.name ?? "the target")", text: $folderText)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            if let problem = run.repositoryProblem {
                Label(problem, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private var accountChoice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(target?.host.name ?? "The target") has no account named \(run.requestedAccount ?? "the same"). Choose the one the session continues on.")
                .font(.callout)
            Picker("Account", selection: Binding(get: { pickedAccount ?? run.accountChoices.first?.id ?? "" },
                                                 set: { pickedAccount = $0 })) {
                ForEach(run.accountChoices) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Text("The conversation will be sent to the organisation behind that account.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(TerminalMoveRun.Step.allCases) { step in
                HStack(alignment: .top, spacing: 8) {
                    icon(for: run.steps[step] ?? .waiting)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title)
                        switch run.steps[step] ?? .waiting {
                        case .failed(let message):
                            Text(message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        case .running:
                            if let detail = run.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                        default:
                            EmptyView()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func icon(for state: TerminalMoveRun.StepState) -> some View {
        switch state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        }
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let started = run.started {
                Label("Moved to \(started.host_name)", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                Text("Branch \(started.branch) in \(started.path)").font(.callout)
                Text(started.wip.label).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(run.notes, id: \.self) { note in
                Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if sourceEnded {
                Label("The original session on \(source.name) was ended.", systemImage: "xmark.circle").font(.callout)
            } else {
                Text("The original session on \(source.name) is still running and now shows where it moved to. "
                     + "Nothing has been deleted.")
                    .font(.callout).foregroundStyle(.secondary)
                if session.worktree == true {
                    Toggle("Also remove its worktree (the branch stays)", isOn: $removeWorktree)
                }
                Button("End Original Session", role: .destructive) { endOriginal(force: false) }
                    .disabled(endingSource)
                if let confirmForce {
                    Label(confirmForce + " They were copied to \(run.started?.host_name ?? "the new host") and checked there. "
                          + "Remove the worktree anyway?", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                    Button("Remove Worktree Anyway", role: .destructive) { endOriginal(force: true) }
                        .disabled(endingSource)
                }
                if let endProblem {
                    Label(endProblem, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                }
            }
        }
    }

    private func endOriginal(force: Bool) {
        endingSource = true
        endProblem = nil
        confirmForce = nil
        Task {
            switch await endSource(removeWorktree, force) {
            case .ended: sourceEnded = true
            case .needsForce(let message): confirmForce = message
            case .failed(let message): endProblem = message
            }
            endingSource = false
        }
    }

    private func begin() {
        guard let target else { return }
        let host = target.host
        run.begin(session: session, source: source, target: host) { newSession, movedTo in
            moved(newSession, host, movedTo)
        }
    }
}

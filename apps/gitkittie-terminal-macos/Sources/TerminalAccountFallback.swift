import SwiftUI

/// What an account does when its agent runs out of subscription limit: nothing, ask first, or continue by itself on
/// the next account in its list. Stored on the host, per account ("claude/.claude-work").
struct TerminalAccountFallback: Codable, Hashable {
    var mode: String
    var trigger: String
    var to: [String]
    /// Titles of `to`, in the same order, when the usage report carries the setting. Never sent to the host.
    var to_titles: [String]?

    static let off = TerminalAccountFallback(mode: "off", trigger: "weekly", to: [])

    var isOn: Bool { mode == "ask" || mode == "automatic" }

    static func triggerName(_ trigger: String) -> String {
        switch trigger {
        case "five_hour": "the 5-hour limit"
        case "both": "the weekly or 5-hour limit"
        default: "the weekly limit"
        }
    }

    /// "Ask at the weekly limit, then Claude Personal, Claude Spare" or "Off".
    func summary(titles: [String]) -> String {
        guard isOn else { return "Off" }
        let action = mode == "automatic" ? "Switch automatically" : "Ask"
        let names = titles.isEmpty ? to : titles
        return "\(action) at \(Self.triggerName(trigger)) → \(names.joined(separator: ", "))"
    }
}

/// The limit message an agent shows on its screen, matched with the account's recorded usage by the host.
struct TerminalLimitHit: Codable, Hashable {
    let window: String?
    let windows: [String]?
    let label: String?
    let resets_at: TimeInterval?
    let resets_text: String?
    let corroborated: Bool?
    let account: String?
    let title: String?

    var windowName: String {
        switch window {
        case "five_hour": "5-hour limit"
        case "weekly": "weekly limit"
        default: label ?? "usage limit"
        }
    }
}

/// What the host will do, or offers to do, about a limit: continue on another account of the same agent.
struct TerminalLimitSwitch: Codable, Hashable {
    let mode: String
    /// offer (Ask, waiting for an answer), automatic (the host switches by itself), blocked or dismissed.
    var state: String
    let from: String
    let from_title: String?
    let to: String?
    let to_title: String?
    let reason: String?
}

/// A switch the host made a moment ago for this session, so the new session can say why it runs on another account.
struct TerminalAccountSwitch: Codable, Hashable {
    let from: String
    let to: String
    let window: String?
    let at: TimeInterval
    let kind: String?
    let from_title: String?
    let to_title: String?
}

enum TerminalLimitAnswer {
    case switched(TerminalSession)
    case dismissed
}

extension TerminalSession {
    /// A limit message for this session worth showing: the host matched it with the usage and has something to say.
    var limitBanner: (hit: TerminalLimitHit, offer: TerminalLimitSwitch)? {
        guard let hit = limit_hit, let offer = limit_switch, offer.state != "dismissed" else { return nil }
        return (hit, offer)
    }
}

extension TerminalHTTP {
    private struct FallbackReply: Decodable {
        let account_fallbacks: [String: TerminalAccountFallback]
    }

    /// Sets one account's fallback; the host keeps the others. Returns every account's setting now in effect.
    static func saveAccountFallback(key: String, _ setting: TerminalAccountFallback,
                                    on host: TerminalHost) async throws -> [String: TerminalAccountFallback] {
        struct Change: Encodable {
            let key: String
            let mode: String
            let trigger: String
            let to: [String]
        }
        struct Body: Encodable { let account_fallback: Change }
        var request = try request(host.endpoint("host-settings"), hostID: host.id)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(
            Body(account_fallback: Change(key: key, mode: setting.mode, trigger: setting.trigger, to: setting.to)))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15
        let reply: FallbackReply = try await fetch(request, on: host)
        return reply.account_fallbacks
    }

    private struct LimitReply: Decodable {
        let session: TerminalSession?
        let dismissed: Bool?
    }

    /// Answers a limit offer: continue on the fallback account, or not now.
    static func answerLimitSwitch(_ session: TerminalSession, on host: TerminalHost, switchNow: Bool) async throws
        -> TerminalLimitAnswer {
        struct Body: Encodable {
            let socket: String
            let id: String
            let generation: String
            let action: String
        }
        var request = try request(host.endpoint("session-limit-switch"), hostID: host.id)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(Body(socket: session.socket, id: session.id,
                                                         generation: session.generation,
                                                         action: switchNow ? "switch" : "dismiss"))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        let reply: LimitReply = try await fetch(request, on: host)
        if switchNow {
            guard let replacement = reply.session else {
                throw TerminalHostError.detail("The host did not start the session on the other account.")
            }
            return .switched(replacement)
        }
        return .dismissed
    }
}

/// The setting for one account: when the fallback applies, and the accounts to continue on, in order.
struct AccountFallbackSheet: View {
    struct Choice: Identifiable, Hashable {
        let id: String
        let title: String
    }

    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let key: String
    let accountTitle: String
    /// The other accounts of the same agent.
    let choices: [Choice]
    let canEdit: Bool
    let saved: ([String: TerminalAccountFallback]) -> Void

    @State private var mode: String
    @State private var trigger: String
    @State private var order: [String]
    @State private var working = false
    @State private var issue: String?

    init(host: TerminalHost, key: String, accountTitle: String, choices: [Choice], current: TerminalAccountFallback?,
         canEdit: Bool, saved: @escaping ([String: TerminalAccountFallback]) -> Void) {
        self.host = host
        self.key = key
        self.accountTitle = accountTitle
        self.choices = choices
        self.canEdit = canEdit
        self.saved = saved
        let known = Set(choices.map(\.id))
        _mode = State(initialValue: current?.mode ?? "off")
        _trigger = State(initialValue: current?.trigger ?? "weekly")
        _order = State(initialValue: (current?.to ?? []).filter { known.contains($0) })
    }

    private func title(_ id: String) -> String { choices.first { $0.id == id }?.title ?? id }
    private var remaining: [Choice] { choices.filter { !order.contains($0.id) } }
    private var invalid: Bool { mode != "off" && order.isEmpty }

    var body: some View {
        TerminalSheet(title: "Fallback for \(accountTitle)") {
            Form {
                Section {
                    Picker("When a limit is reached", selection: $mode) {
                        Text("Do nothing").tag("off")
                        Text("Ask me first").tag("ask")
                        Text("Switch automatically").tag("automatic")
                    }
                    .accessibilityIdentifier("fallback-mode")
                    if mode != "off" {
                        Picker("Which limit", selection: $trigger) {
                            Text("Weekly limit").tag("weekly")
                            Text("5-hour limit").tag("five_hour")
                            Text("Weekly or 5-hour limit").tag("both")
                        }
                        .accessibilityIdentifier("fallback-trigger")
                    }
                } footer: {
                    Text(mode == "off"
                         ? "Sessions on this account stay as they are when its limit runs out."
                         : "When the agent shows its own limit message and the recorded usage agrees, the session continues on the first account below that still has room: the same conversation, folder, model and mode. The conversation is copied to that account, which sends it to the organisation behind it. Your last message is not sent again.")
                }
                if mode != "off" {
                    Section("Continue on, in order") {
                        ForEach(Array(order.enumerated()), id: \.element) { index, id in
                            HStack(spacing: 10) {
                                Text("\(index + 1).").foregroundStyle(.secondary).monospacedDigit()
                                Text(title(id))
                                Spacer(minLength: 0)
                                Button("Move Up", systemImage: "arrow.up") { order.swapAt(index, index - 1) }
                                    .disabled(index == 0)
                                Button("Move Down", systemImage: "arrow.down") { order.swapAt(index, index + 1) }
                                    .disabled(index == order.count - 1)
                                Button("Remove", systemImage: "minus.circle") { order.remove(at: index) }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(!canEdit || working)
                        }
                        if !remaining.isEmpty {
                            Menu("Add Account", systemImage: "plus.circle") {
                                ForEach(remaining) { choice in
                                    Button(choice.title) { order.append(choice.id) }
                                }
                            }
                            .disabled(!canEdit || working)
                        } else if order.isEmpty {
                            Text("This agent has no other signed-in account on this host.").foregroundStyle(.secondary)
                        }
                    }
                }
                if !canEdit {
                    Section {
                        Label("Only a device that manages this host can change the fallback.", systemImage: "lock")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if working { Section { ProgressView("Saving…") } }
                if let issue {
                    Section { Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
                }
            }
        } secondary: {
            Button("Cancel") { dismiss() }.disabled(working)
        } primary: {
            Button("Save", action: save)
                .disabled(!canEdit || working || invalid)
                .accessibilityIdentifier("fallback-save")
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private func save() {
        guard canEdit, !working, !invalid else { return }
        working = true
        issue = nil
        let setting = TerminalAccountFallback(mode: mode, trigger: trigger, to: mode == "off" ? [] : order)
        Task {
            defer { working = false }
            do {
                saved(try await TerminalHTTP.saveAccountFallback(key: key, setting, on: host))
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

/// "Claude Work hit its weekly limit · Continue on Claude Personal?" pinned above a session, and the notice a new
/// session carries after the host moved it to another account.
struct TerminalLimitBanner: View {
    let hit: TerminalLimitHit
    let offer: TerminalLimitSwitch
    let working: Bool
    let issue: String?
    let switchNow: () -> Void
    let notNow: () -> Void

    private var headline: String {
        "\(offer.from_title ?? hit.title ?? "This account") hit its \(hit.windowName)"
    }

    private var resets: String? {
        guard let at = hit.resets_at else { return hit.resets_text.map { "Resets \($0)" } }
        let date = Date(timeIntervalSince1970: at)
        guard date > .now else { return nil }
        return "Resets \(date.formatted(.relative(presentation: .named)))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.dots.needle.100percent").foregroundStyle(.orange)
                Text(headline).font(.subheadline.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 4)
                if working || offer.state == "automatic" { ProgressView().controlSize(.small) }
            }
            if let resets { Text(resets).font(.caption).foregroundStyle(.secondary) }
            switch offer.state {
            case "offer":
                Text("Continue on \(offer.to_title ?? "another account")? The conversation, folder, model and mode carry over. Your last message is not sent again.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Not Now", action: notNow).buttonStyle(.bordered)
                    Button("Switch to \(offer.to_title ?? "Fallback")", action: switchNow).buttonStyle(.borderedProminent)
                }
                .disabled(working)
            case "automatic":
                Text("Switching to \(offer.to_title ?? "another account") once the agent is idle.")
                    .font(.caption).foregroundStyle(.secondary)
            default:
                if let reason = offer.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-limit-banner")
    }
}

/// Shown on a session while a switch the person chose waits for the agent to finish its task.
struct TerminalQueuedSwitchNotice: View {
    let queued: TerminalPendingAccountSwitch
    let cancel: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "clock").foregroundStyle(.tint)
            Text("Will continue on \(queued.to_title ?? "the other account") when the current task finishes.")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Cancel", action: cancel).buttonStyle(.borderless).font(.caption)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-queued-switch-notice")
    }
}

struct TerminalAccountSwitchNotice: View {
    let change: TerminalAccountSwitch
    let dismiss: () -> Void

    private var window: String {
        change.window == "five_hour" ? "5-hour limit" : "weekly limit"
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "arrow.triangle.swap").foregroundStyle(.tint)
            Text(change.kind == "manual" || change.kind == "queued"
                 ? "Switched to \(change.to_title ?? "another account") from \(change.from_title ?? "the previous account"). The conversation carried over; nothing was sent again."
                 : "Continued on \(change.to_title ?? "another account") after \(change.from_title ?? "the previous account") hit its \(window). Your last message was not sent again.")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-account-switch-notice")
    }
}

/// An account that has used up a limit, and the account to start on instead: the first of its own fallback list
/// that still has room, else the host's recommendation.
enum TerminalLimitSuggestion {
    struct Warning: Equatable {
        let message: String
        let useAccount: String?
        let useTitle: String?
    }

    static func exhausted(_ account: TerminalUsageAccount, now: Date) -> TerminalUsageWindow? {
        guard account.state == "ok" else { return nil }
        let blocked = account.windows.filter { $0.isExhausted && ($0.resets_at ?? .infinity) > now.timeIntervalSince1970 }
        return blocked.max { ($0.resets_at ?? 0) < ($1.resets_at ?? 0) }
    }

    static func warning(for chosen: String, agent: String, in accounts: [TerminalUsageAccount], now: Date = .now) -> Warning? {
        let same = accounts.filter { $0.agent == agent }
        guard let account = same.first(where: { $0.account == chosen }),
              let window = exhausted(account, now: now) else { return nil }
        let reset = window.resets_at.map { Date(timeIntervalSince1970: $0) }
        let when = reset.map { " It resets \($0.formatted(.relative(presentation: .named)))." } ?? ""
        let message = "\(account.title) has used up its \(window.label.lowercased()) limit.\(when)"
        func usable(_ candidate: TerminalUsageAccount) -> Bool {
            candidate.account != chosen && candidate.state == "ok" && exhausted(candidate, now: now) == nil
        }
        let listed = (account.fallback?.to ?? []).compactMap { id in same.first { $0.account == id } }.first(where: usable)
        let other = listed ?? same.first { $0.use_next != nil && usable($0) }
        return Warning(message: message, useAccount: other?.account, useTitle: other?.title)
    }
}

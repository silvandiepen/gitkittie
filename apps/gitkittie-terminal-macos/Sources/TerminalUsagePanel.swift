import SwiftUI

/// Colours for the usage views, from the app's own surfaces on each platform.
enum UsageStyle {
    static var card: Color {
        #if os(macOS)
        Theme.card
        #else
        MobileTerminalTheme.surface
        #endif
    }

    static var bar: Color {
        #if os(macOS)
        Theme.bar
        #else
        MobileTerminalTheme.surface
        #endif
    }

    static var stroke: Color {
        #if os(macOS)
        Theme.stroke
        #else
        MobileTerminalTheme.line
        #endif
    }

    static var accent: Color {
        #if os(macOS)
        Theme.accent
        #else
        MobileTerminalTheme.accent
        #endif
    }

    /// Calm below 75%, a warning from 75%, critical from 90%.
    static func tone(_ percent: Double) -> Color {
        percent >= 90 ? .red : percent >= 75 ? .orange : accent
    }

    static func dot(for account: TerminalUsageAccount) -> Color {
        switch account.state {
        case "ok": account.worstWindow.map { tone($0.used_percent) } ?? .secondary
        case "signed_out", "unavailable": .orange
        default: .secondary
        }
    }
}

/// A ring that fills with the used share, or with what is left; the percentage sits in its middle.
struct TerminalUsageRing: View {
    let value: Double?
    var lineWidth: CGFloat = 6
    var showsValue = true
    /// Fill and show what is left instead of what is used.
    var showsRemaining = false
    var label: String

    var body: some View {
        ZStack {
            Circle().stroke(UsageStyle.stroke.opacity(0.6), lineWidth: lineWidth)
            if let value {
                let shown = showsRemaining ? 100 - value : value
                if shown > 0 {
                    Circle()
                        .trim(from: 0, to: min(1, max(0.001, shown / 100)))
                        .stroke(showsRemaining ? UsageStyle.accent : UsageStyle.tone(value),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            if showsValue {
                Text(value.map { "\(Int((showsRemaining ? 100 - $0 : $0).rounded()))" } ?? "–")
                    .font(.system(.caption, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .padding(lineWidth + 2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

private struct TerminalUsageBadge: View {
    let text: String
    let symbol: String
    var color: Color = .secondary

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
    }
}

/// A thin bar that fills with what is left of a limit: a neutral track, one accent, an empty track at zero.
private struct TerminalUsageRemainingBar: View {
    let remaining: Double
    var muted = false

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(UsageStyle.stroke.opacity(0.6))
                if remaining > 0 {
                    Capsule().fill(UsageStyle.accent.opacity(muted ? 0.3 : 1))
                        .frame(width: max(4, min(1, remaining / 100) * proxy.size.width))
                }
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

/// One limit of one account in a fixed place: "5-hour", "38% left", a bar, and when it resets.
private struct TerminalUsageLimitCell: View {
    let title: String
    let window: TerminalUsageWindow?
    let now: Date
    /// The host could not be refreshed: this is the last reading it gave.
    var lastKnown = false

    private var passed: Bool {
        guard let window else { return false }
        return window.hasEnded || window.resets_at.map { Date(timeIntervalSince1970: $0) <= now } == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let window {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    flag(window)
                    Text(passed ? "Reset" : "\(TerminalUsageFormat.percent(window.remaining)) left")
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                }
                TerminalUsageRemainingBar(remaining: passed ? 100 : window.remaining, muted: passed)
                ForEach(notes(window), id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
            } else {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text("\(title) limit not reported").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private func flag(_ window: TerminalUsageWindow) -> some View {
        if !passed && window.isExhausted {
            Label("Limit reached", systemImage: "exclamationmark.octagon.fill")
                .font(.caption2.weight(.semibold)).foregroundStyle(.orange)
        } else if !passed && window.isLow {
            Label("Low", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.semibold)).foregroundStyle(.orange)
        }
    }

    private func notes(_ window: TerminalUsageWindow) -> [String] {
        var lines: [String] = []
        if let reset = TerminalUsageFormat.reset(window, now: now) { lines.append(reset) }
        if let age = window.staleAge(now: now), !passed { lines.append(TerminalUsageFormat.lastReported(age: age)) }
        if lastKnown { lines.append("Last known") }
        return lines
    }

    private var accessibilityText: String {
        guard let window else { return "\(title) limit not reported" }
        var parts = [title, passed ? "reset, awaiting a new reading" : "\(TerminalUsageFormat.percent(window.remaining)) left"]
        if !passed && window.isExhausted { parts.append("limit reached") } else if !passed && window.isLow { parts.append("low") }
        parts += notes(window).filter { !$0.hasPrefix("Last known") || lastKnown }
        return parts.joined(separator: ", ")
    }
}

/// What is behind an account's numbers: address, plan, credits, extra limits and the hide action.
private struct TerminalUsageAccountDetails: View {
    let account: TerminalUsageAccount
    let now: Date
    let hide: () -> Void
    /// Opens the fallback setting; nil when this account has no other account of its agent to fall back on.
    var editFallback: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let email = account.email {
                Label(email, systemImage: "envelope").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let plan = account.plan {
                Label(plan, systemImage: "creditcard.and.123").font(.caption).foregroundStyle(.secondary)
            }
            if let stamp = account.as_of {
                Label(TerminalUsageFormat.asOf(stamp, now: now), systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(account.extraWindows) { window in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(window.label).font(.caption)
                        Spacer()
                        Text("\(TerminalUsageFormat.percent(window.remaining)) left").font(.caption.weight(.semibold)).monospacedDigit()
                    }
                    TerminalUsageRemainingBar(remaining: window.remaining, muted: window.hasEnded)
                    if let reset = TerminalUsageFormat.reset(window, now: now) {
                        Text(reset).font(.caption2).foregroundStyle(.secondary)
                    }
                    if let used = window.used_usd, let limit = window.limit_usd {
                        Text("$\(used.formatted(.number.precision(.fractionLength(0...2)))) of $\(limit.formatted(.number.precision(.fractionLength(0...2))))\(window.period.map { " \($0)" } ?? "")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 8) {
                if let resets = account.resets_available {
                    TerminalUsageBadge(text: resets == 0 ? "No resets left" : "\(resets) \(resets == 1 ? "reset" : "resets") available",
                                       symbol: "arrow.counterclockwise.circle.fill",
                                       color: resets == 0 ? .secondary : UsageStyle.accent)
                }
                if let credits = account.credits {
                    TerminalUsageBadge(text: credits.unlimited ? "Unlimited credits" : "Credits \(credits.balance ?? "")",
                                       symbol: "creditcard")
                }
            }
            .lineLimit(1)
            if let action = account.actionText, account.action != "set_up" {
                Text(action).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let editFallback {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(account.fallback.map { $0.summary(titles: $0.to_titles ?? []) } ?? "Fallback: Off",
                          systemImage: "arrow.triangle.swap")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Fallback…", action: editFallback).buttonStyle(.borderless).font(.caption)
                        .accessibilityLabel("Fallback for \(account.title)")
                }
            }
            Button("Hide from Usage", systemImage: "eye.slash", action: hide).buttonStyle(.borderless).font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 6)
    }
}

/// Everything about one account in one place: its two limits side by side, what to do next, and the details.
private struct TerminalUsageAccountRow: View {
    let account: TerminalUsageAccount
    let now: Date
    let lastKnown: Bool
    let hide: () -> Void
    var editFallback: (() -> Void)?
    /// A fix offered beside the account: "Turn on usage reporting", "Sign In".
    var action: (title: String, run: () -> Void)?
    var note: String?
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(account.title).font(.headline).lineLimit(2)
                if account.use_next != nil && !lastKnown {
                    TerminalUsageBadge(text: "Use next", symbol: "arrow.forward.circle.fill", color: UsageStyle.accent)
                }
                Spacer(minLength: 0)
            }
            if account.state == "ok" && !account.windows.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 20) { cells }
                    VStack(alignment: .leading, spacing: 10) { cells }
                }
                if let next = account.nextUsefulReset(now: now) {
                    Label("Next useful reset: \(next.window.label) in \(TerminalUsageFormat.duration(next.date.timeIntervalSince(now))) (\(TerminalUsageFormat.clock(next.date, now: now)))",
                          systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.medium))
                }
                if !lastKnown, let forecast = account.forecast, Date(timeIntervalSince1970: forecast.exhausts_at) > now {
                    Label("May hit the \(forecast.label) limit in \(TerminalUsageFormat.approximately(forecast.exhausts_at - now.timeIntervalSince1970)) at recent pace.",
                          systemImage: "chart.line.uptrend.xyaxis")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(account.stateText ?? "No data").font(.caption).foregroundStyle(.secondary)
                    if let action {
                        Button(action.title, action: action.run).buttonStyle(.bordered).controlSize(.small)
                    }
                }
                if let note { Text(note).font(.caption2).foregroundStyle(.secondary) }
            }
            DisclosureGroup("Details", isExpanded: $showsDetails) {
                TerminalUsageAccountDetails(account: account, now: now, hide: hide, editFallback: editFallback)
            }
            .font(.caption)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UsageStyle.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(UsageStyle.stroke, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .contextMenu { Button("Hide from Usage", systemImage: "eye.slash", action: hide) }
    }

    @ViewBuilder private var cells: some View {
        TerminalUsageLimitCell(title: "5-hour", window: account.window(slot: "five_hour"), now: now, lastKnown: lastKnown)
        TerminalUsageLimitCell(title: "Weekly", window: account.window(slot: "weekly"), now: now, lastKnown: lastKnown)
    }
}

/// The account to start the next session on, with why, and a button that starts it.
private struct TerminalUsageRecommendationCard: View {
    let account: TerminalUsageAccount
    let reason: String
    let start: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "arrow.forward.circle.fill").font(.title3).foregroundStyle(UsageStyle.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Use next").font(.caption).foregroundStyle(.secondary)
                Text("\(account.title) · \(reason)").font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("New session", action: start).buttonStyle(.borderedProminent).controlSize(.small)
        }
        .padding(14)
        .background(UsageStyle.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(UsageStyle.accent.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Starts a new session on this account")
    }
}

private struct TerminalUsageUpcoming: View {
    struct Entry: Identifiable {
        let id: String
        let name: String
        let window: TerminalUsageWindow
        let date: Date
    }

    let entries: [Entry]
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
                HStack(alignment: .top, spacing: 12) {
                    Circle().fill(UsageStyle.accent).frame(width: 8, height: 8)
                        .padding(.top, 6).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(entry.name) · \(entry.window.label)").font(.subheadline)
                        Text("in \(TerminalUsageFormat.duration(entry.date.timeIntervalSince(now))) · \(TerminalUsageFormat.clock(entry.date, now: now))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text("\(TerminalUsageFormat.percent(entry.window.remaining)) left")
                        .font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.top, 6)
    }
}

/// The full usage panel: one row per account with both limits, the account to use next, and the fix beside each problem.
struct TerminalUsagePanel: View {
    @Environment(\.dismiss) private var dismiss
    let model: TerminalUsageModel
    let hosts: [TerminalHost]
    /// Whether this device may change a host's agent setup; without that, Turn On has no button to offer.
    var maySetUp: (TerminalHost) -> Bool = { _ in false }
    /// The Agent Setup sheet for a host, shown over this panel; the panel reads the limits again when it closes.
    var setupSheet: (TerminalHost) -> AnyView = { _ in AnyView(EmptyView()) }
    /// Opens the sign-in sheet, after this panel has closed.
    var signIn: () -> Void = {}
    /// Opens New Session on a host with an agent and an account chosen, after this panel has closed.
    var startSession: (TerminalHost, String, String) -> Void = { _, _, _ in }
    @AppStorage(TerminalUsageHidden.storageKey) private var hidden = TerminalUsageHidden()
    @State private var settingUp: TerminalHost?
    @State private var fallbackTarget: FallbackTarget?
    @State private var tool = "claude"
    @State private var showingStats = false

    private struct FallbackTarget: Identifiable {
        let host: TerminalHost
        let account: TerminalUsageAccount
        var id: String { "\(host.id.uuidString)/\(account.id)" }
    }

    private var shownHosts: [TerminalHost] {
        hosts.filter { !(model.reports[$0.id] ?? []).isEmpty || model.problems[$0.id] != nil }
    }

    private var hiddenCount: Int {
        hosts.reduce(0) { total, host in
            total + (model.reports[host.id] ?? []).filter { hidden.contains($0, on: host.id) }.count
        }
    }

    private var visibleCount: Int {
        hosts.reduce(0) { $0 + hidden.visible(model.reports[$1.id] ?? [], on: $1.id).count }
    }

    var body: some View {
        TerminalSheet(title: "Agent Usage") {
            TimelineView(.periodic(from: .now, by: 30)) { timeline in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        emptyState
                        ForEach(shownHosts) { host in hostBlock(host, now: timeline.date) }
                        if visibleCount > 0 {
                            Text("Bars show what is left. Claude reports its limits with each reply, so its numbers are as of the last one. Codex limits are read when this panel opens.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
                }
            }
        } secondary: {
            Button("Refresh") { Task { await model.refresh(hosts) } }.disabled(model.refreshing)
            Button("Stats", systemImage: "chart.bar.xaxis") { showingStats = true }
        } primary: {
            Button("Done") { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 560)
        #endif
        .task { await model.refresh(hosts) }
        .onChange(of: hidden) { Task { await model.refresh(hosts) } }
        .sheet(isPresented: $showingStats) { TerminalStatsView(hosts: hosts) }
        .sheet(item: $settingUp, onDismiss: { Task { await model.refresh(hosts) } }) { setupSheet($0) }
        .sheet(item: $fallbackTarget, onDismiss: { Task { await model.refresh(hosts) } }) { target in
            AccountFallbackSheet(
                host: target.host, key: target.account.id, accountTitle: target.account.title,
                choices: (model.reports[target.host.id] ?? [])
                    .filter { $0.agent == target.account.agent && $0.account != target.account.account && $0.state != "signed_out" }
                    .map { AccountFallbackSheet.Choice(id: $0.account, title: $0.title) },
                current: target.account.fallback, canEdit: maySetUp(target.host)) { _ in }
        }
    }

    /// Loading, no signed-in accounts, or every account hidden: each with the button that fixes it.
    @ViewBuilder private var emptyState: some View {
        if !model.hasLoaded || (model.refreshing && shownHosts.isEmpty) {
            ProgressView("Reading limits…")
        } else if shownHosts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("No signed-in accounts").font(.headline)
                Text("Sign in to Claude or Codex on a host to see its limits here.").foregroundStyle(.secondary)
                Button("Sign In") { signIn(); dismiss() }.buttonStyle(.borderedProminent)
            }
        } else if visibleCount == 0 && hiddenCount > 0 {
            VStack(alignment: .leading, spacing: 8) {
                Text("Every account is hidden").font(.headline)
                Text("\(hiddenCount) \(hiddenCount == 1 ? "account is" : "accounts are") hidden from Usage.").foregroundStyle(.secondary)
                Button("Show accounts") { for host in hosts { hidden.showAll(on: host.id) } }.buttonStyle(.borderedProminent)
            }
        }
    }

    /// Claude accounts first, then Codex, each by name: the same order every time.
    private func ordered(_ accounts: [TerminalUsageAccount]) -> [TerminalUsageAccount] {
        accounts.sorted { ($0.agent == "claude" ? 0 : 1, $0.title) < ($1.agent == "claude" ? 0 : 1, $1.title) }
    }

    @ViewBuilder private func hostBlock(_ host: TerminalHost, now: Date) -> some View {
        let everything = model.reports[host.id] ?? []
        let accounts = ordered(hidden.visible(everything, on: host.id))
        let hiddenAccounts = everything.filter { hidden.contains($0, on: host.id) }
        let upcoming = upcomingEntries(accounts.filter { !$0.windows.isEmpty }, now: now)
        let problem = model.problems[host.id]
        let lastKnown = problem != nil && !everything.isEmpty
        VStack(alignment: .leading, spacing: 14) {
            if shownHosts.count > 1 || problem != nil {
                hostHeader(host, problem: problem, lastKnown: lastKnown)
            }
            if !accounts.isEmpty {
                if !lastKnown { recommendation(host, accounts: accounts) }
                if let warning = sameLoginWarning(accounts) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(accounts) { account in
                    TerminalUsageAccountRow(account: account, now: now, lastKnown: lastKnown,
                                            hide: { hidden.hide(account, on: host.id) },
                                            editFallback: everything.contains { $0.agent == account.agent && $0.account != account.account }
                                                ? { fallbackTarget = FallbackTarget(host: host, account: account) } : nil,
                                            action: button(for: account, on: host),
                                            note: account.action == "set_up" && !maySetUp(host) ? Self.cannotSetUp : nil)
                }
            }
            if !upcoming.isEmpty {
                DisclosureGroup("All resets") { TerminalUsageUpcoming(entries: upcoming, now: now) }
                    .font(.subheadline)
            }
            if !hiddenAccounts.isEmpty && !accounts.isEmpty {
                hiddenRow(hiddenAccounts, on: host)
            }
        }
    }

    private func hostHeader(_ host: TerminalHost, problem: String?, lastKnown: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if shownHosts.count > 1 {
                    Label(host.name, systemImage: host.displayIcon).font(.title3.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 0)
                if problem != nil {
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await model.refresh(hosts) } }
                        .buttonStyle(.bordered).controlSize(.small).disabled(model.refreshing)
                }
            }
            if let problem {
                Label(lastKnown ? "Could not refresh. Showing the last known readings. \(problem)" : problem,
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The tool to start the next session with, and the account the host recommends for it.
    @ViewBuilder private func recommendation(_ host: TerminalHost, accounts: [TerminalUsageAccount]) -> some View {
        let tools = ["claude", "codex"].filter { agent in accounts.contains { $0.agent == agent } }
        let chosen = tools.contains(tool) ? tool : (tools.first ?? "claude")
        let candidates = accounts.filter { $0.agent == chosen && $0.state == "ok" }
        VStack(alignment: .leading, spacing: 8) {
            if tools.count > 1 {
                Picker("Start with", selection: $tool) {
                    ForEach(tools, id: \.self) { Text($0 == "claude" ? "Claude" : "Codex").tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Tool to start with")
            }
            if let pick = candidates.first(where: { $0.use_next != nil }), let reason = pick.use_next?.reason {
                TerminalUsageRecommendationCard(account: pick, reason: reason) {
                    startSession(host, pick.agent, pick.account)
                    dismiss()
                }
            } else if candidates.count > 1 {
                Text("No recommendation right now: readings are out of date or no account has room.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// One warning for accounts that share a login, naming both, however many rows it applies to.
    private func sameLoginWarning(_ accounts: [TerminalUsageAccount]) -> String? {
        var seen = Set<String>()
        var lines: [String] = []
        for account in accounts {
            guard let other = account.same_login_as else { continue }
            let names = [account.title, other].sorted()
            guard seen.insert(names.joined(separator: "|")).inserted else { continue }
            lines.append("\(names[0]) and \(names[1]) are signed in as the same login\(account.email.map { " (\($0))" } ?? ""). Run /login in a session on the one that should be different.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func hiddenRow(_ accounts: [TerminalUsageAccount], on host: TerminalHost) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "eye.slash").foregroundStyle(.secondary).accessibilityHidden(true)
            Text("\(accounts.count) hidden").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Menu("Show") {
                ForEach(accounts) { account in
                    Button(account.title) { hidden.show(account, on: host.id) }
                }
                if accounts.count > 1 {
                    Divider()
                    Button("Show All") { hidden.showAll(on: host.id) }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Show hidden accounts")
        }
    }

    private static let cannotSetUp = "This device may not change Agent Setup on this host. Turn it on from Terminal on that Mac, or from a device allowed to manage it."

    private func button(for account: TerminalUsageAccount, on host: TerminalHost) -> (title: String, run: () -> Void)? {
        switch account.action {
        case "set_up": maySetUp(host) ? ("Turn on usage reporting", { settingUp = host }) : nil
        case "sign_in": ("Sign In", { signIn(); dismiss() })
        default: nil
        }
    }

    private func upcomingEntries(_ accounts: [TerminalUsageAccount], now: Date) -> [TerminalUsageUpcoming.Entry] {
        accounts.flatMap { account in
            account.windows.compactMap { window -> TerminalUsageUpcoming.Entry? in
                guard !window.hasEnded, let resets = window.resets_at else { return nil }
                let date = Date(timeIntervalSince1970: resets)
                guard date > now else { return nil }
                return TerminalUsageUpcoming.Entry(id: "\(account.id)/\(window.id)", name: account.title, window: window, date: date)
            }
        }
        .sorted { $0.date < $1.date }
        .prefix(24).map { $0 }
    }
}

/// Mini gauges for the sidebar bar: one ring per account with its short name. Each opens the full panel.
struct TerminalUsageGauges: View {
    let model: TerminalUsageModel
    let hosts: [TerminalHost]
    let open: () -> Void
    @AppStorage(TerminalUsageHidden.storageKey) private var hidden = TerminalUsageHidden()

    private struct Entry: Identifiable {
        let host: UUID
        let account: TerminalUsageAccount
        var id: String { TerminalUsageHidden.key(account, on: host) }
    }

    private var entries: [Entry] {
        hosts.flatMap { host in
            hidden.visible(model.reports[host.id] ?? [], on: host.id).map { Entry(host: host.id, account: $0) }
        }
    }

    var body: some View {
        if let summary = model.summary(hosts: hosts, hidden: hidden) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(entries) { entry in
                        let account = entry.account
                        Button(action: open) {
                            HStack(spacing: 5) {
                                TerminalUsageRing(value: account.worstWindow?.used_percent, lineWidth: 3, showsValue: false,
                                                  label: account.title)
                                    .frame(width: 20, height: 20)
                                Text(account.worstWindow.map { "\(account.shortTitle) \(Int($0.used_percent.rounded()))%" }
                                     ?? "\(account.shortTitle) –")
                                    .font(.caption2).lineLimit(1).fixedSize()
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(account.stateText.map { "\(account.title): \($0)" } ?? account.title)
                        .contextMenu {
                            Button("Open Usage", systemImage: "gauge.with.dots.needle.33percent", action: open)
                            Button("Hide from Usage", systemImage: "eye.slash") { hidden.hide(account, on: entry.host) }
                        }
                        .accessibilityLabel("\(account.title), \(account.worstWindow.map { "\(Int($0.used_percent.rounded())) percent used" } ?? account.stateText ?? "no data")")
                        .accessibilityHint("Opens the usage panel")
                    }
                }
            }
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("terminal-usage-summary")
            .accessibilityLabel("Agent usage: \(summary)")
        }
    }
}

/// The usage at a glance for the sidebar's single-row bar: one ring for the account with the least left, its percentage and
/// name (the name drops out before it would be cut off), and a warning dot when a limit is nearly used up or an account
/// needs setup. One click opens the full per-account panel. The context menu moves the bar to a notch on an edge.
struct TerminalUsageSummary: View {
    let model: TerminalUsageModel
    let hosts: [TerminalHost]
    let open: () -> Void
    var controller: TerminalUsageBarController?
    @AppStorage(TerminalUsageHidden.storageKey) private var hidden = TerminalUsageHidden()

    private var accounts: [TerminalUsageAccount] {
        hosts.flatMap { hidden.visible(model.reports[$0.id] ?? [], on: $0.id) }
            .sorted { ($0.worstWindow?.used_percent ?? -1) > ($1.worstWindow?.used_percent ?? -1) }
    }

    private func needsAttention(_ account: TerminalUsageAccount) -> Bool {
        (account.worstWindow?.used_percent ?? 0) >= 90 || ["not_set_up", "signed_out", "unavailable"].contains(account.state)
    }

    var body: some View {
        if let tightest = accounts.first {
            let percent = tightest.worstWindow.map { "\(Int($0.used_percent.rounded()))%" } ?? "–"
            let warning = accounts.contains(where: needsAttention)
            let spoken = accounts.map { account in
                "\(account.title), \(account.worstWindow.map { "\(Int($0.used_percent.rounded())) percent used" } ?? account.stateText ?? "no data")"
            }.joined(separator: ". ")
            Button(action: open) {
                ViewThatFits(in: .horizontal) {
                    content(tightest, percent: percent, name: tightest.shortTitle, warning: warning)
                    content(tightest, percent: percent, name: nil, warning: warning)
                }
                .padding(.horizontal, 6).padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(accounts.map { account in
                "\(account.title): \(account.worstWindow.map { "\(Int($0.used_percent.rounded()))% used" } ?? account.stateText ?? "no data")"
            }.joined(separator: "\n"))
            .contextMenu {
                Button("Open Usage", systemImage: "gauge.with.dots.needle.33percent", action: open)
                if let controller {
                    Button("Move to Left Edge", systemImage: "rectangle.lefthalf.inset.filled") { controller.move(to: .left) }
                    Button("Move to Right Edge", systemImage: "rectangle.righthalf.inset.filled") { controller.move(to: .right) }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Agent usage")
            .accessibilityValue(spoken + (warning ? ". A limit is nearly used up or an account needs setup" : ""))
            .accessibilityHint("Opens the usage panel")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("terminal-usage-summary")
        }
    }

    private func content(_ account: TerminalUsageAccount, percent: String, name: String?, warning: Bool) -> some View {
        HStack(spacing: 5) {
            TerminalUsageRing(value: account.worstWindow?.used_percent, lineWidth: 3, showsValue: false, label: account.title)
                .frame(width: 18, height: 18)
                .overlay(alignment: .topTrailing) {
                    if warning { Circle().fill(.orange).frame(width: 7, height: 7).offset(x: 3, y: -3) }
                }
            Text(percent).font(.caption.weight(.semibold)).monospacedDigit()
            if let name { Text(name).font(.caption2).foregroundStyle(.secondary) }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// The floating bar at the foot of the sidebar: rounded, on a material, inset from the edges.
struct TerminalFloatingBar<Content: View>: View {
    /// With a controller the bar shows a grip to drag it to an edge, where it folds into a notch.
    var controller: TerminalUsageBarController?
    @ViewBuilder let content: Content

    init(controller: TerminalUsageBarController? = nil, @ViewBuilder content: () -> Content) {
        self.controller = controller
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if let controller { TerminalUsageBarGrip(controller: controller).padding(.top, -6).padding(.bottom, -6) }
            content
        }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(UsageStyle.bar.opacity(0.82))
                }
            }
            .overlay(shape.stroke(UsageStyle.stroke, lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 10, y: 3)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .padding(.top, 4)
    }
}

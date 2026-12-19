import Charts
import SwiftUI

/// Tokens and estimated cost per agent, model, subscription, device and project, over every connected host.
/// Cost is what the same tokens would cost at API list prices: on a subscription nothing is billed per token.
struct TerminalStatsView: View {
    @Environment(\.dismiss) private var dismiss
    let hosts: [TerminalHost]
    @State private var model = TerminalStatsModel()
    @State private var range = TerminalStatsRange.month
    @State private var metric = TerminalStatsMetric.tokens
    @State private var grouping = TerminalStatsGrouping.model
    @State private var sort = TerminalStatsSort.recent
    @State private var deviceFilter: String?
    @State private var accountFilter: String?
    @State private var agentFilter: String?
    @State private var statusFilter = TerminalStatsStatus.all
    @State private var showsAllSessions = false

    private static let sessionPage = 25

    var body: some View {
        TerminalSheet(title: "Agent Stats") {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Picker("Range", selection: $range) {
                        ForEach(TerminalStatsRange.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Range")
                    notes
                    if !model.hasLoaded {
                        ProgressView("Reading stats…")
                    } else if model.rows.isEmpty && model.sessions.isEmpty {
                        emptyState
                    } else {
                        tiles
                        chart
                        breakdowns
                        sessionList
                    }
                    Text(footnote).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
        } secondary: {
            Button("Refresh") { reload() }.disabled(model.loading)
        } primary: {
            Button("Done") { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 640)
        #endif
        .task(id: range) { await model.refresh(hosts, days: range.days) }
    }

    private func reload() { Task { await model.refresh(hosts, days: range.days) } }

    private var footnote: String {
        "Cost is an estimate at API list prices" + (model.pricesVersion.map { " (\($0))" } ?? "")
            + ". On a subscription nothing is billed per token. Models without a known price show tokens only. Killed sessions stay counted: the numbers come from the agents' own transcript files."
    }

    // MARK: Notes and empty state

    @ViewBuilder private var notes: some View {
        ForEach(model.notes, id: \.id) { note in
            Label(note.text, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if model.reading {
            Label("Reading transcripts for the first time. Numbers fill in as they are read.", systemImage: "hourglass")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No agent activity").font(.headline)
            Text("Nothing was recorded in this range. Claude Code and Codex sessions on your hosts appear here.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Tiles

    private var tiles: some View {
        let total = model.rows.total
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) { tileContent(total) }
            VStack(spacing: 12) { tileContent(total) }
        }
    }

    @ViewBuilder private func tileContent(_ total: TerminalStatsTotal) -> some View {
        TerminalStatsTile(title: "Tokens", value: TerminalStatsFormat.tokens(total.tokens),
                          detail: "\(total.requests.formatted()) requests")
        TerminalStatsTile(title: "Estimated cost", value: TerminalStatsFormat.cost(total.cost),
                          detail: total.unpricedTokens > 0
                              ? "+ \(TerminalStatsFormat.tokens(total.unpricedTokens)) tokens without a price" : "API list prices")
        TerminalStatsTile(title: "Sessions", value: "\(model.sessions.count)",
                          detail: "\(model.sessions.filter(\.session.live).count) live")
    }

    // MARK: Chart

    private struct Bar: Identifiable {
        let day: Date
        let series: String
        let value: Double
        var id: String { "\(day.timeIntervalSince1970)/\(series)" }
    }

    /// The series of the chart: the six largest groups, the rest together as "Other".
    private var bars: [Bar] {
        let rows = model.rows
        let top = Set(rows.slices(by: grouping).sorted { $0.total.value(metric) > $1.total.value(metric) }
            .prefix(6).map(\.name))
        var sums: [Date: [String: Double]] = [:]
        for row in rows {
            let name = row.label(grouping)
            let series = top.contains(name) ? name : "Other"
            let value = metric == .tokens ? Double(row.day.total_tokens) : (row.day.cost ?? 0)
            sums[row.date, default: [:]][series, default: 0] += value
        }
        return sums.flatMap { day, series in series.map { Bar(day: day, series: $0.key, value: $0.value) } }
            .sorted { ($0.day, $0.series) < ($1.day, $1.series) }
    }

    private var chart: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("By day").font(.headline)
                Spacer()
                Picker("Show", selection: $metric) {
                    ForEach(TerminalStatsMetric.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).frame(maxWidth: 160).labelsHidden()
                .accessibilityLabel("Chart value")
            }
            Picker("Group by", selection: $grouping) {
                ForEach(TerminalStatsGrouping.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Group by")
            let data = bars
            Chart(data) { bar in
                BarMark(x: .value("Day", bar.day, unit: .day), y: .value(metric.rawValue, bar.value))
                    .foregroundStyle(by: .value(grouping.rawValue, bar.series))
            }
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let number = value.as(Double.self) {
                            Text(metric == .tokens ? TerminalStatsFormat.tokens(Int(number)) : TerminalStatsFormat.cost(number))
                        }
                    }
                }
            }
            .chartLegend(position: .bottom, alignment: .leading)
            .frame(height: 220)
            .accessibilityLabel("Stacked bars by day")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UsageStyle.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(UsageStyle.stroke, lineWidth: 1))
    }

    // MARK: Breakdowns

    private var breakdowns: some View {
        VStack(alignment: .leading, spacing: 16) {
            TerminalStatsBreakdown(title: "Models", slices: model.rows.slices(by: .model), metric: metric,
                                   name: TerminalStatsFormat.model)
            TerminalStatsBreakdown(title: "Subscriptions", slices: model.rows.slices(by: .subscription), metric: metric)
            TerminalStatsBreakdown(title: "Devices", slices: model.rows.slices(by: .device), metric: metric)
            TerminalStatsBreakdown(title: "Projects", slices: projectSlices, metric: metric)
        }
    }

    private var projectSlices: [TerminalStatsSlice] {
        var sums: [String: TerminalStatsTotal] = [:]
        for row in model.sessions {
            let session = row.session
            var total = sums[session.project ?? "No project", default: TerminalStatsTotal()]
            total.tokens += session.total_tokens
            total.requests += session.requests
            total.cost += session.cost ?? 0
            total.unpricedTokens += session.unpriced_tokens
            sums[session.project ?? "No project"] = total
        }
        return sums.map { TerminalStatsSlice(name: $0.key, total: $0.value) }
    }

    // MARK: Sessions

    private var filtered: [TerminalStatsSessionRow] {
        let rows = model.sessions.filter { row in
            (deviceFilter == nil || row.device == deviceFilter)
                && (accountFilter == nil || row.session.account_title == accountFilter)
                && (agentFilter == nil || row.session.agent == agentFilter)
                && statusFilter.accepts(row.session)
        }
        switch sort {
        case .recent: return rows.sorted { $0.session.last_at > $1.session.last_at }
        case .tokens: return rows.sorted { $0.session.total_tokens > $1.session.total_tokens }
        case .cost: return rows.sorted { ($0.session.cost ?? -1) > ($1.session.cost ?? -1) }
        }
    }

    private var sessionList: some View {
        let rows = filtered
        let shown = showsAllSessions ? rows : Array(rows.prefix(Self.sessionPage))
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sessions").font(.headline)
                Text("\(rows.count)").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Picker("Sort", selection: $sort) {
                    ForEach(TerminalStatsSort.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu).fixedSize()
            }
            filters
            if rows.isEmpty {
                Text("No sessions match these filters.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(shown) { TerminalStatsSessionCard(row: $0) }
            if rows.count > shown.count {
                Button("Show all \(rows.count) sessions") { showsAllSessions = true }.buttonStyle(.bordered)
            }
        }
    }

    private var filters: some View {
        let devices = Array(Set(model.sessions.map(\.device))).sorted()
        let accounts = Array(Set(model.sessions.map(\.session.account_title))).sorted()
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterMenu("Device", selection: $deviceFilter, options: devices)
                filterMenu("Account", selection: $accountFilter, options: accounts)
                filterMenu("Agent", selection: $agentFilter, options: ["claude", "codex"], title: { $0.capitalized })
                Picker("Status", selection: $statusFilter) {
                    ForEach(TerminalStatsStatus.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu).fixedSize()
            }
        }
    }

    private func filterMenu(_ label: String, selection: Binding<String?>, options: [String],
                            title: @escaping (String) -> String = { $0 }) -> some View {
        Menu {
            Button("All \(label.lowercased())s") { selection.wrappedValue = nil }
            ForEach(options, id: \.self) { option in
                Button { selection.wrappedValue = option } label: {
                    if selection.wrappedValue == option { Label(title(option), systemImage: "checkmark") } else { Text(title(option)) }
                }
            }
        } label: {
            Text(selection.wrappedValue.map(title) ?? "All \(label.lowercased())s")
        }
        .menuStyle(.button).fixedSize()
    }
}

enum TerminalStatsRange: String, CaseIterable, Identifiable {
    case today, week, month, quarter
    var id: String { rawValue }
    var days: Int { switch self { case .today: 1; case .week: 7; case .month: 30; case .quarter: 90 } }
    var title: String { switch self { case .today: "Today"; case .week: "7 days"; case .month: "30 days"; case .quarter: "90 days" } }
}

enum TerminalStatsSort: String, CaseIterable, Identifiable {
    case recent, cost, tokens
    var id: String { rawValue }
    var title: String { switch self { case .recent: "Last activity"; case .cost: "Cost"; case .tokens: "Tokens" } }
}

enum TerminalStatsStatus: String, CaseIterable, Identifiable {
    case all, live, ended
    var id: String { rawValue }
    var title: String { switch self { case .all: "Live and ended"; case .live: "Live"; case .ended: "Ended" } }
    func accepts(_ session: TerminalStatsSession) -> Bool {
        switch self { case .all: true; case .live: session.live; case .ended: !session.live }
    }
}

private struct TerminalStatsTile: View {
    let title: String
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title.weight(.semibold)).monospacedDigit()
            Text(detail).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UsageStyle.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(UsageStyle.stroke, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// A ranked list with a bar per entry, scaled to the largest.
private struct TerminalStatsBreakdown: View {
    let title: String
    let slices: [TerminalStatsSlice]
    let metric: TerminalStatsMetric
    var name: (String) -> String = { $0 }

    var body: some View {
        let ordered = slices.sorted { $0.total.value(metric) > $1.total.value(metric) }
        let largest = max(ordered.first?.total.value(metric) ?? 0, 1)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ForEach(ordered.prefix(8)) { slice in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(name(slice.name)).font(.subheadline).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(TerminalStatsFormat.tokens(slice.total.tokens)).font(.subheadline).monospacedDigit()
                        Text(slice.total.cost > 0 || slice.total.unpricedTokens == 0 ? TerminalStatsFormat.cost(slice.total.cost) : "tokens only")
                            .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                            .frame(minWidth: 70, alignment: .trailing)
                    }
                    GeometryReader { proxy in
                        Capsule().fill(UsageStyle.accent.opacity(0.7))
                            .frame(width: max(3, proxy.size.width * slice.total.value(metric) / largest))
                    }
                    .frame(height: 4)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UsageStyle.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(UsageStyle.stroke, lineWidth: 1))
    }
}

private struct TerminalStatsSessionCard: View {
    let row: TerminalStatsSessionRow

    private var session: TerminalStatsSession { row.session }

    private var title: String { session.name ?? session.project ?? String(session.id.prefix(8)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: session.agent == "claude" ? "sparkle" : "chevron.left.forwardslash.chevron.right")
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                Text(title).font(.headline).lineLimit(1)
                badge
                Spacer(minLength: 0)
            }
            Text([session.project, row.device, session.plan.map { "\(session.account_title) · \($0)" } ?? session.account_title]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Text(session.models.map(TerminalStatsFormat.model).joined(separator: ", "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            HStack(spacing: 12) {
                Text(TerminalStatsFormat.tokens(session.total_tokens) + " tokens").monospacedDigit()
                Text(session.cost.map(TerminalStatsFormat.cost) ?? "tokens only").monospacedDigit()
                if session.subagent_tokens > 0 {
                    Text("\(TerminalStatsFormat.tokens(session.subagent_tokens)) in subagents").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text(Date(timeIntervalSince1970: session.last_at), format: .relative(presentation: .named))
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UsageStyle.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(UsageStyle.stroke, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private var badge: some View {
        let color: Color = session.live ? .green : .secondary
        return Text(session.live ? "Live" : "Ended")
            .font(.caption.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }
}

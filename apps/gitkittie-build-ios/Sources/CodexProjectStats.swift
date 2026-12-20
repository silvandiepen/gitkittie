import SwiftUI

struct CodexProjectStats: View {
    let workflow: ProjectWorkflow
    let allowance: CodexAllowance?
    let accountStatus: String?
    let signedIn: Bool
    let busy: Bool
    let refresh: () -> Void

    var body: some View {
        Form {
            Group {
                Section("Codex Account Allowance") {
                    if let allowance {
                        if let plan = allowance.planType { LabeledContent("Plan", value: plan.capitalized) }
                        ForEach(Array(allowance.windows.enumerated()), id: \.offset) { index, window in
                            VStack(alignment: .leading, spacing: 6) {
                                let minutes = window.windowDurationMins
                                let windowName = minutes.map { "\(Duration.seconds($0 * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated))) window" }
                                LabeledContent(windowName ?? (index == 0 ? "Primary window" : "Secondary window"),
                                               value: "\(max(0, 100 - window.usedPercent))% left")
                                ProgressView(value: Double(min(max(window.usedPercent, 0), 100)), total: 100)
                                    .accessibilityLabel("Allowance used")
                                if let reset = window.resetsAt {
                                    Text("Resets \(Date(timeIntervalSince1970: reset), format: .dateTime.month().day().hour().minute())")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let accountStatus { Text(accountStatus).foregroundStyle(.secondary) }
                    Button("Refresh Codex Allowance", systemImage: "arrow.clockwise", action: refresh)
                        .disabled(!signedIn || busy)
                    if !signedIn { Text("Connect ChatGPT in Accounts to check your allowance.") }
                }
                statistics("This Project", usage: workflow.usage)
                statistics("All Projects on This iPhone", usage: workflow.totalUsage)
                Section {
                    Text("Counts completed Codex idea, ticket, and build turns in GitKittie Build. Token counts are shown when Codex reports them. Usage in ChatGPT and interactive terminal sessions is outside this view.")
                        .foregroundStyle(.secondary)
                }
            }.themedRows()
        }
        .themedList()
        .navigationTitle("Codex Usage")
    }

    private func statistics(_ title: String, usage: CodexProjectUsage) -> some View {
        Section(title) {
            LabeledContent("Completed turns", value: usage.turns.formatted())
            if usage.meteredTurns > 0 {
                LabeledContent("Input tokens", value: usage.input.formatted())
                LabeledContent("Cached input tokens", value: usage.cachedInput.formatted())
                LabeledContent("Output tokens", value: usage.output.formatted())
            }
            if usage.meteredTurns < usage.turns {
                LabeledContent("Turns with token counts", value: usage.meteredTurns.formatted())
            }
        }
    }
}

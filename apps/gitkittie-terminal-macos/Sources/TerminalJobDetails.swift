import SwiftUI

private struct TerminalJobRecord: Decodable {
    let profile: String
    let project: String
    let state: String
    let revision: String
    let parent: String
    let exit_status: Int?
    let message: String?
    let terminal_error: String?
    let artifact: String?
    let cancel_requested: Bool
    let can_cancel: Bool
    let kind: String?
    let isolation: String?

    var active: Bool { state == "queued" || state == "running" }
}

struct TerminalJobDetails: View {
    let host: TerminalHost
    let id: String
    let resolveParent: (String) -> (name: String, open: () -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var record: TerminalJobRecord?
    @State private var problem: String?
    @State private var confirming = false
    @State private var cancelling = false
    @State private var pollGeneration = 0

    var body: some View {
        TerminalSheet(title: "Job Details") {
            Form {
                Group {
                    if let record {
                        Section {
                            LabeledContent("Host", value: host.name)
                            LabeledContent("Project", value: record.project)
                            LabeledContent("Profile", value: record.profile)
                            if record.isolation == "offline" {
                                LabeledContent("Workload", value: record.kind == "agent" ? "Agent · Offline" : "Command · Offline")
                            }
                        #if os(macOS)
                            LabeledContent("Status") {
                                Text(record.state.capitalized)
                                    .accessibilityLabel("Job status, \(record.state.capitalized)")
                                    .accessibilityIdentifier("job-status")
                            }
                        #else
                            LabeledContent("Status", value: record.state.capitalized)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Job status")
                                .accessibilityValue(record.state.capitalized)
                                .accessibilityIdentifier("job-status")
                        #endif
                            if let code = record.exit_status { LabeledContent("Exit status", value: String(code)) }
                            if let message = record.message { Text(message).foregroundStyle(.secondary) }
                            if let terminalError = record.terminal_error {
                                Text(terminalError).foregroundStyle(.orange)
                            }
                        }
                        Section("Source") {
                            Text(record.revision).font(.caption.monospaced()).textSelection(.enabled)
                            if let parent = resolveParent(record.parent) {
                                Button {
                                    dismiss()
                                    parent.open()
                                } label: {
                                    LabeledContent("Parent session", value: parent.name)
                                }
                                .accessibilityIdentifier("job-open-parent")
                            } else {
                                LabeledContent("Parent session", value: record.parent)
                                    .textSelection(.enabled)
                            }
                            LabeledContent("Job ID", value: id)
                            if let artifact = record.artifact { LabeledContent("Patch", value: artifact) }
                        }
                        if record.active && record.can_cancel {
                            Button(record.cancel_requested ? "Cancellation Requested" : "Cancel Job…", role: .destructive) {
                                confirming = true
                            }
                            .disabled(cancelling || record.cancel_requested)
                        }
                    } else if problem == nil {
                        ProgressView()
                    }
                    if let problem { Text(problem).foregroundStyle(.orange) }
                }.mobileTerminalRows()
            }
            .formStyle(.grouped)
        } secondary: {
        } primary: {
            Button("Done") { dismiss() }
        }
        .alert("Cancel this job?", isPresented: $confirming) {
            Button("Keep Running", role: .cancel) {}
            Button("Cancel Job", role: .destructive) {
                Task { await cancel() }
            }
        }
        .task {
            while !Task.isCancelled {
                let generation = pollGeneration
                do {
                    let latest = try await fetch()
                    if !cancelling && generation == pollGeneration {
                        record = latest
                        problem = nil
                        if !latest.active { return }
                    }
                } catch {
                    if !Task.isCancelled && !cancelling && generation == pollGeneration {
                        problem = error.localizedDescription
                    }
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 370)
        #endif
    }

    private func cancel() async {
        cancelling = true
        pollGeneration += 1
        defer { cancelling = false }
        do {
            record = try await fetch(cancel: true)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func fetch(cancel: Bool = false) async throws -> TerminalJobRecord {
        let endpoint = host.endpoint("jobs").appendingPathComponent(id)
        let url = cancel ? endpoint.appendingPathComponent("cancel") : endpoint
        var request = try TerminalHTTP.request(url, hostID: host.id)
        if cancel { request.httpMethod = "POST" }
        return try await TerminalHTTP.fetch(request, on: host)
    }

}

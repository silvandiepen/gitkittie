import SwiftUI

struct ProjectBoardView: View {
    let workflow: ProjectWorkflow
    let busy: () -> Bool
    let codexConnected: () -> Bool
    let status: () -> String?
    let triage: (ProjectTicket) -> Void
    let saveBoard: () -> Void
    let capture: (String, Data?, Bool) -> Bool
    let attachment: (ProjectTicket) -> Data?
    @State private var showsFeedback = false

    var body: some View {
        List {
            Section {
                Button("Capture Feedback", systemImage: "plus.bubble") { showsFeedback = true }
                    .disabled(busy())
                if let status = status() { Text(status).font(.footnote).foregroundStyle(.secondary) }
                if let error = workflow.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            }
            .themedRows()
            ForEach(ProjectLane.allCases) { lane in
                Section {

                    let tickets = workflow.board.tickets.filter { $0.lane == lane }
                    if tickets.isEmpty {
                        Text("No tickets").foregroundStyle(.secondary)
                    }
                    ForEach(tickets) { ticket in
                        NavigationLink {
                            Form {
                                Group {
                                    Section {
                                        Text(ticket.body).textSelection(.enabled)
                                        if let data = attachment(ticket), let image = UIImage(data: data) {
                                            Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("Annotated screenshot")
                                        }
                                    }
                                    Section("Status") {
                                        Picker("Lane", selection: Binding(
                                            get: {
                                                workflow.board.tickets.first { $0.number == ticket.number }?.lane ?? lane
                                            },
                                            set: { destination in
                                                workflow.moveTicket(ticket.number, to: destination)
                                                saveBoard()
                                            }
                                        )) {
                                            ForEach(ProjectLane.allCases) { Text($0.name).tag($0) }
                                        }
                                    }
                                    .disabled(busy())
                                    if ticket.isFeedback == true {
                                        Section {
                                            Button("Create Follow-Up Tickets with Codex", systemImage: "sparkles") { triage(ticket) }
                                                .disabled(busy() || !codexConnected())
                                            if let status = status() { Text(status).font(.footnote).foregroundStyle(.secondary) }
                                        }
                                        let followUps = workflow.board.tickets.filter { $0.feedbackFor == ticket.number }
                                        if !followUps.isEmpty {
                                            Section("Follow-up tickets") {
                                                ForEach(followUps) { followUp in
                                                    VStack(alignment: .leading, spacing: 4) {
                                                        Text(followUp.title)
                                                        Text("\(followUp.id) • \(followUp.lane.name)")
                                                            .font(.caption).foregroundStyle(.secondary)
                                                    }
                                                    .accessibilityElement(children: .combine)
                                                }
                                            }
                                        }
                                    }
                                }.themedRows()
                            }
                            .themedList()
                            .navigationTitle(ticket.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ticket.title)
                                Text(ticket.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    LabeledContent(lane.name, value: workflow.board.tickets.filter { $0.lane == lane }.count.formatted())
                }
                .themedRows()
            }
        }
        .themedList()
        .navigationTitle("Project Board")
        .sheet(isPresented: $showsFeedback) {
            ProjectFeedbackCapture(codexConnected: codexConnected(), busy: busy(), save: capture)
        }
    }
}

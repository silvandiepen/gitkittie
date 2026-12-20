import Foundation
import SwiftUI

struct ProjectBuildRecord: Codable, Identifiable {
    struct Activity: Codable, Identifiable {
        let id: UUID
        let date: Date
        let message: String
    }

    let id: UUID
    let projectID: UUID
    let started: Date
    let finished: Date?
    let phase: String
    let status: String
    let steps: [String]
    let completed: [String]
    let changedFiles: [String]
    let activity: [Activity]

    func interrupted(at date: Date = Date()) -> Self {
        guard finished == nil else { return self }
        return Self(id: id, projectID: projectID, started: started, finished: date, phase: "Build interrupted",
                    status: "GitKittie Build was closed or the project changed before this operation completed. You can retry from the workspace.",
                    steps: steps, completed: completed, changedFiles: changedFiles, activity: activity)
    }

    static func location(for projectID: UUID) throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Workspaces").appending(path: projectID.uuidString).appending(path: "BuildHistory.json")
    }

    static func load(for projectID: UUID) throws -> [Self] {
        let file = try location(for: projectID)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([Self].self, from: Data(contentsOf: file))
    }

    static func save(_ history: [Self], for projectID: UUID) throws {
        let file = try location(for: projectID)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Array(history.prefix(50))).write(to: file, options: .atomic)
    }
}

struct ProjectBuildHistoryView: View {
    let history: [ProjectBuildRecord]

    var body: some View {
        List {
            Group {
                if history.isEmpty {
                    ContentUnavailableView("No Builds Yet", systemImage: "hammer", description: Text("Start a build to see its steps and results here."))
                }
                ForEach(history) { record in
                    NavigationLink {
                        detail(record)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(record.phase, systemImage: record.finished == nil ? "clock" : record.completed.count == record.steps.count ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .font(.headline)
                            Text(record.started, format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                            Text(record.status).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }.themedRows()
        }
        .themedList()
        .navigationTitle("Build History")
    }

    private func detail(_ record: ProjectBuildRecord) -> some View {
        List {
            Group {
                Section {
                    Text(record.status).textSelection(.enabled)
                    ForEach(record.steps, id: \.self) { step in
                        Label(step, systemImage: record.completed.contains(step) ? "checkmark.circle.fill" : "circle")
                    }
                }
                if !record.changedFiles.isEmpty {
                    Section("Changed Files") {
                        ForEach(record.changedFiles, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                }
                Section("Activity") {
                    ForEach(record.activity.reversed()) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.date, format: .dateTime.hour().minute().second()).font(.caption).foregroundStyle(.secondary)
                            Text(event.message).textSelection(.enabled)
                        }
                    }
                }
            }.themedRows()
        }.themedList().navigationTitle(record.phase)
    }
}

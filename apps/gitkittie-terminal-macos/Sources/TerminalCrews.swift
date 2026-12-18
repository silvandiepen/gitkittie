import SwiftUI

// Crews (GITKITTIE-203, GITKITTIE-204): a master agent and its slaves on one Tasks board, each a Claude Code or
// Codex session on any host. The host types the crew skill's command into an agent; the board's `crew` page,
// which the master writes, is how the members learn about each other.

/// Another member of a crew as Terminal names it to an agent: its board handle and role.
struct CrewMemberRef: Codable, Hashable {
    var handle: String
    var role: String
}

/// One agent session that can be in a crew: where it runs and who it is on the board.
struct CrewAgent: Identifiable, Hashable {
    let host: TerminalHost
    let session: TerminalSession

    var id: [String] { [host.id.uuidString] + session.stableIdentity }
    /// `<tool>-<device>`, as the host names it. Older hosts send none.
    var handle: String? { session.agent_handle }
    var crew: CrewRole? { session.crew }
    var toolName: TerminalAgentName? { session.agent_name.flatMap(TerminalAgentName.init(rawValue:)) }
}

/// One crew: a board, its master (if any) and slaves.
struct CrewGroup: Identifiable {
    let board: String
    let members: [CrewAgent]

    var id: String { board }
    var master: CrewAgent? { members.first { $0.crew?.role == "master" } }
    var slaves: [CrewAgent] { members.filter { $0.crew?.role == "slave" } }
}

/// The request for one agent, and the change it makes.
struct CrewInstruction {
    enum Change { case join(CrewRole), leave(board: String) }
    let agent: CrewAgent
    let change: Change
}

enum CrewPlanner {
    /// The crews among `agents`, by board, masters first.
    static func groups(_ agents: [CrewAgent]) -> [CrewGroup] {
        var byBoard: [String: [CrewAgent]] = [:]
        for agent in agents {
            guard let board = agent.crew?.board else { continue }
            byBoard[board, default: []].append(agent)
        }
        let boards = byBoard.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return boards.map { board in CrewGroup(board: board, members: byBoard[board]!.sorted(by: memberOrder)) }
    }

    /// Masters first, then by handle.
    private static func memberOrder(_ a: CrewAgent, _ b: CrewAgent) -> Bool {
        let aMaster = a.crew?.role == "master", bMaster = b.crew?.role == "master"
        if aMaster != bMaster { return aMaster }
        return (a.handle ?? a.session.name) < (b.handle ?? b.session.name)
    }

    /// Agents that run Claude Code or Codex and are in no crew.
    static func free(_ agents: [CrewAgent]) -> [CrewAgent] {
        agents.filter { $0.crew == nil }.sorted { a, b in
            let left = a.handle ?? "", right = b.handle ?? ""
            return left != right ? left < right : a.session.name < b.session.name
        }
    }

    /// Why `target` can't take a role on `board`, or nil. Two agents of one tool on one device may share a crew:
    /// the host gives the second its own handle (`claude-pro-2`, GITKITTIE-208).
    static func conflict(for target: CrewAgent, board: String, among agents: [CrewAgent]) -> String? {
        target.handle == nil ? "Update Terminal on \(target.host.name) to use crews." : nil
    }

    /// What to tell whom when `target` becomes `role` on `board` (nil: leaves its crew).
    ///
    /// The target hears its role and the rest of the crew. A master that is replaced becomes a slave. The crew's
    /// master (when it is not the target) hears the new line-up, so it updates the board's crew page, which the
    /// slaves reread. Slaves are not interrupted otherwise.
    ///
    /// `targetHandle` is the handle the host gave the target when it joined; it can differ from the one it had
    /// (a second `claude-pro` becomes `claude-pro-2`), and the others must hear the new one.
    static func instructions(for target: CrewAgent, role: String?, board: String, among agents: [CrewAgent],
                             targetHandle: String? = nil) -> [CrewInstruction] {
        let oldBoard = target.crew?.board
        var lineup: [String: (agent: CrewAgent, role: String)] = [:]
        for agent in agents where agent.crew?.board == board && agent.id != target.id {
            lineup[agent.id.joined(separator: "/")] = (agent, agent.crew!.role)
        }
        var result: [CrewInstruction] = []
        var demoted: CrewAgent?
        if role == "master", let current = lineup.values.first(where: { $0.role == "master" }) {
            lineup[current.agent.id.joined(separator: "/")] = (current.agent, "slave")
            demoted = current.agent
        }
        func members(excluding agent: CrewAgent, extra: [(CrewAgent, String)] = []) -> [CrewMemberRef] {
            (lineup.values.map { ($0.agent, $0.role) } + extra)
                .filter { $0.0.id != agent.id }
                .compactMap { pair in
                    (pair.0.id == target.id ? targetHandle ?? pair.0.handle : pair.0.handle)
                        .map { CrewMemberRef(handle: $0, role: pair.1) }
                }
        }
        let withTarget: [(CrewAgent, String)] = role.map { [(target, $0)] } ?? []
        if let role {
            result.append(CrewInstruction(agent: target, change: .join(
                CrewRole(role: role, board: board, members: members(excluding: target)))))
        } else if let oldBoard {
            result.append(CrewInstruction(agent: target, change: .leave(board: oldBoard)))
        }
        if let demoted {
            result.append(CrewInstruction(agent: demoted, change: .join(
                CrewRole(role: "slave", board: board, members: members(excluding: demoted, extra: withTarget)))))
        }
        if role != "master", let master = lineup.values.first(where: { $0.role == "master" })?.agent {
            result.append(CrewInstruction(agent: master, change: .join(
                CrewRole(role: "master", board: board, members: members(excluding: master, extra: withTarget)))))
        }
        // Moving to another board: the old crew's master hears that this member left.
        if let oldBoard, oldBoard != board,
           let oldMaster = agents.first(where: { $0.crew?.board == oldBoard && $0.crew?.role == "master" && $0.id != target.id }),
           !result.contains(where: { $0.agent.id == oldMaster.id }) {
            let remaining = agents.filter { $0.crew?.board == oldBoard && $0.id != target.id && $0.id != oldMaster.id }
                .compactMap { agent in agent.handle.map { CrewMemberRef(handle: $0, role: agent.crew!.role) } }
            result.append(CrewInstruction(agent: oldMaster, change: .join(
                CrewRole(role: "master", board: oldBoard, members: remaining))))
        }
        return result
    }
}

extension TerminalHTTP {
    struct CrewChange: Decodable {
        let session: TerminalSession
        let remembered: Bool
    }

    /// Make a running agent a crew master or slave, or take it out of its crew. The host types the crew skill's
    /// command into the agent; another device holding the session's input makes the host refuse.
    static func changeCrew(_ session: TerminalSession, on host: TerminalHost,
                           change: CrewInstruction.Change) async throws -> CrewChange {
        struct Body: Encodable {
            var crew: CrewRole?
            var leave: String?
        }
        guard var parts = URLComponents(url: host.endpoint("session-crew", session: session),
                                       resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.scheme = host.url.scheme
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        request.httpMethod = "POST"
        switch change {
        case .join(let crew): request.httpBody = try JSONEncoder().encode(Body(crew: crew))
        case .leave(let board): request.httpBody = try JSONEncoder().encode(Body(leave: board))
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await fetch(request, on: host)
    }
}

/// The crew role on a sidebar row: a crown for a master, a smaller mark for a slave.
struct TerminalCrewBadge: View {
    let crew: CrewRole

    var body: some View {
        Image(systemName: crew.role == "master" ? "crown.fill" : "person.2.fill")
            .font(.caption2)
            .foregroundStyle(crew.role == "master" ? Color.yellow : Color.secondary)
            .help("\(crew.role == "master" ? "Master" : "Slave") of the \(crew.board) crew")
            .accessibilityLabel("\(crew.role == "master" ? "Master" : "Slave") of the \(crew.board) crew")
    }
}

/// Crew actions for one agent: the role on its board, joining another crew, or leaving.
struct TerminalCrewMenu: View {
    let agent: CrewAgent
    let boards: [String]
    let apply: (_ role: String?, _ board: String) -> Void
    let newCrew: () -> Void

    var body: some View {
        Menu("Crew", systemImage: "person.3") {
            if let crew = agent.crew {
                Text("\(crew.role == "master" ? "Master" : "Slave") of \(crew.board)")
                if crew.role != "master" { Button("Make Master of \(crew.board)", systemImage: "crown") { apply("master", crew.board) } }
                if crew.role != "slave" { Button("Make Slave of \(crew.board)", systemImage: "person.2") { apply("slave", crew.board) } }
                Button("Leave the \(crew.board) Crew", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    apply(nil, crew.board)
                }
            }
            let others = boards.filter { $0 != agent.crew?.board }
            if !others.isEmpty {
                Divider()
                ForEach(others, id: \.self) { board in
                    Menu("Join \(board)") {
                        Button("As Master", systemImage: "crown") { apply("master", board) }
                        Button("As Slave", systemImage: "person.2") { apply("slave", board) }
                    }
                }
            }
            Divider()
            Button("New Crew…", systemImage: "plus") { newCrew() }
        }
        .disabled(agent.handle == nil)
    }
}

/// Every agent on every connected host, by crew: who is master and slave of which board, and who is free.
struct TerminalCrewsPanel: View {
    let agents: [CrewAgent]
    let change: (CrewAgent, String?, String) async throws -> Void
    let open: (CrewAgent) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var working: Set<[String]> = []
    @State private var problem: String?
    @State private var newCrewFor: CrewAgent?
    @State private var newBoard = ""
    @State private var newRole = "master"

    private var groups: [CrewGroup] { CrewPlanner.groups(agents) }
    private var boards: [String] { groups.map(\.board) }

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                }
                if groups.isEmpty {
                    Section {
                        Text("No crews yet. A crew is one master agent and its slaves on one Tasks board: the master hands cards to the slaves, each slave works its cards on a branch and opens a pull request, the master reviews and merges. Pick an agent below and start a crew.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.members) { row($0) }
                        if group.master == nil {
                            Label("No master: make one of these the master.", systemImage: "exclamationmark.circle")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    } header: {
                        HStack {
                            Label(group.board, systemImage: "rectangle.3.group")
                            Spacer()
                            Text("\(group.slaves.count) slave\(group.slaves.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                        }
                    }
                }
                let free = CrewPlanner.free(agents)
                if !free.isEmpty {
                    Section("Not in a Crew") { ForEach(free) { row($0) } }
                } else if agents.isEmpty {
                    Section {
                        Text("No Claude Code or Codex sessions are running on your hosts.").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Crews")
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 440)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("New Crew", isPresented: Binding(get: { newCrewFor != nil }, set: { if !$0 { newCrewFor = nil } })) {
                TextField("Board", text: $newBoard)
                Button("Start as Master") { startNewCrew(role: "master") }
                Button("Start as Slave") { startNewCrew(role: "slave") }
                Button("Cancel", role: .cancel) { newCrewFor = nil }
            } message: {
                Text("The Tasks board this crew works on, e.g. Bronto Bay.")
            }
        }
    }

    private func row(_ agent: CrewAgent) -> some View {
        HStack(spacing: 10) {
            if let name = agent.toolName {
                TerminalAgentMark(name: name, size: 20).frame(width: 24, height: 24)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(agent.handle ?? agent.toolName?.label ?? "Agent").font(.body.weight(.semibold)).monospaced()
                    if let crew = agent.crew {
                        Text(crew.role == "master" ? "Master" : "Slave")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background((crew.role == "master" ? Color.yellow : Color.secondary).opacity(0.2), in: Capsule())
                    }
                }
                Text([agent.session.name, agent.host.name, agent.session.agentActivity?.state?.label]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if agent.handle == nil {
                    Text("Update Terminal on \(agent.host.name) to use crews").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if working.contains(agent.id) { ProgressView().controlSize(.small) }
            Button { open(agent); dismiss() } label: { Image(systemName: "arrow.up.forward.square") }
                .buttonStyle(.borderless).help("Open this session")
            TerminalCrewMenu(agent: agent, boards: boards,
                             apply: { role, board in run(agent, role: role, board: board) },
                             newCrew: { newBoard = ""; newCrewFor = agent })
                .labelStyle(.iconOnly)
                .fixedSize()
                .disabled(working.contains(agent.id))
        }
        .padding(.vertical, 2)
    }

    private func startNewCrew(role: String) {
        guard let agent = newCrewFor else { return }
        let board = newBoard.trimmingCharacters(in: .whitespacesAndNewlines)
        newCrewFor = nil
        guard !board.isEmpty else { return }
        run(agent, role: role, board: board)
    }

    private func run(_ agent: CrewAgent, role: String?, board: String) {
        working.insert(agent.id)
        problem = nil
        Task {
            do { try await change(agent, role, board) } catch { problem = error.localizedDescription }
            working.remove(agent.id)
        }
    }
}

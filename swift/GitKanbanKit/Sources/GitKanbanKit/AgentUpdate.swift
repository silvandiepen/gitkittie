import Foundation
import TasksAgentTools

/// One append-only agent update stored as its own file in a board repository.
public struct AgentUpdate: Codable, Sendable, Equatable, Identifiable {
    public typealias Kind = AgentUpdateKind
    public let timestamp: String
    public let agent: String
    public let cardID: String?
    public let kind: Kind
    public let text: String
    public let review: String?
    public var id: String { "\(timestamp)|\(agent)|\(cardID ?? "")|\(text)" }

    public init(timestamp: String, agent: String, cardID: String?, kind: Kind, text: String, review: String? = nil) {
        self.timestamp = timestamp; self.agent = agent; self.cardID = cardID; self.kind = kind; self.text = text; self.review = review
    }
}

/// Deterministic operations for the per-entry JSON format. A unique path per entry means
/// two agents can append simultaneously without a read/modify/write race.
public enum AgentUpdateFormat {
    public static func encode(_ update: AgentUpdate) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(update)
    }
    public static func decode(_ data: Data) throws -> AgentUpdate { try JSONDecoder().decode(AgentUpdate.self, from: data) }
    public static func path(for update: AgentUpdate, uniqueID: UUID = UUID()) -> String {
        let day = String(update.timestamp.prefix(10))
        return "updates/\(day)/\(update.timestamp.replacingOccurrences(of: ":", with: "-") )-\(uniqueID.uuidString.lowercased()).json"
    }
    public static func ordered(_ updates: [AgentUpdate]) -> [AgentUpdate] {
        updates.sorted { $0.timestamp == $1.timestamp ? $0.id > $1.id : $0.timestamp > $1.timestamp }
    }
    public static func filtered(_ updates: [AgentUpdate], agent: String? = nil, kind: AgentUpdate.Kind? = nil) -> [AgentUpdate] {
        ordered(updates).filter { (agent == nil || $0.agent == agent) && (kind == nil || $0.kind == kind) }
    }
}

public struct BoardAgentUpdate: Sendable, Identifiable, Equatable {
    public let boardID: String
    public let boardName: String
    public let update: AgentUpdate
    public var id: String { boardID + "|" + update.id }
}

public struct BoardProgressSummary: Sendable, Identifiable, Equatable {
    public let boardID: String
    public let boardName: String
    public let lanes: [String: Int]
    public let latestByCard: [String: AgentUpdate]
    public var id: String { boardID }
}

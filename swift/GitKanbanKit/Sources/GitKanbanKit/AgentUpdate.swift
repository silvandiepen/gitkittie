import Foundation
import GitKittieKit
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
    public let title: String?
    public let detail: String?
    public let images: [String]?
    public var id: String {
        [timestamp, agent, cardID ?? "", text, title ?? "", detail ?? ""]
            .joined(separator: "|") + (images ?? []).joined(separator: "|")
    }

    public var displayTitle: String {
        AgentUpdateFormat.specificTitle(title, summary: text)
            ?? cardID.map { "Update on \($0)" }
            ?? "Untitled update"
    }

    /// Keep the original summary when it adds information or contains Markdown.
    public var displaySummary: String? {
        let summary = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return nil }
        let plainTitle = displayTitle.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        let plainSummary = summary.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        return plainTitle.caseInsensitiveCompare(plainSummary) == .orderedSame ? nil : text
    }

    public init(timestamp: String, agent: String, cardID: String?, kind: Kind, text: String, review: String? = nil,
                title: String? = nil, detail: String? = nil, images: [String]? = nil) {
        self.timestamp = timestamp; self.agent = agent; self.cardID = cardID; self.kind = kind; self.text = text; self.review = review
        self.title = title; self.detail = detail; self.images = images
    }
}

/// Deterministic operations for the per-entry JSON format. A unique path per entry means
/// two agents can append simultaneously without a read/modify/write race.
public enum AgentUpdateFormat {
    private static let genericTitles: Set<String> = [
        "update", "task update", "status update", "progress", "in progress", "progress update",
        "progres update", "done", "completed", "work completed", "completion update",
        "blocked", "blocker", "blocked update", "question", "question update", "untitled update"
    ]

    /// Older writers can omit a title. Use the first meaningful sentence from their summary.
    static func specificTitle(_ title: String?, summary: String) -> String? {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), isSpecific(title) {
            return title
        }
        let rendered = MarkdownBlocks.renderedText(MarkdownBlocks.parse(summary))
        var candidate: String?
        #if !canImport(Darwin)
        // Foundation on Linux cannot enumerate sentences: split after . ! ? and line ends.
        var sentence = ""
        for character in rendered {
            sentence.append(character)
            guard ".!?\n".contains(character) else { continue }
            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            sentence = ""
            if isSpecific(trimmed) { candidate = trimmed; break }
        }
        if candidate == nil, isSpecific(sentence.trimmingCharacters(in: .whitespacesAndNewlines)) {
            candidate = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #else
        rendered.enumerateSubstrings(in: rendered.startIndex..<rendered.endIndex, options: .bySentences) { sentence, _, _, stop in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), isSpecific(sentence)
            else { return }
            candidate = sentence
            stop = true
        }
        #endif
        guard let candidate else { return nil }
        let limit = 88
        if candidate.count > limit {
            let prefix = candidate.prefix(limit)
            let end = prefix.lastIndex(where: \.isWhitespace) ?? prefix.endIndex
            return String(prefix[..<end]) + "…"
        }
        return candidate.hasSuffix(".") ? String(candidate.dropLast()) : candidate
    }

    private static func isSpecific(_ title: String) -> Bool {
        let key = title.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
        return !key.isEmpty && !genericTitles.contains(key)
    }

    public static func encode(_ update: AgentUpdate) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(update)
    }
    public static func decode(_ data: Data) throws -> AgentUpdate { try JSONDecoder().decode(AgentUpdate.self, from: data) }
    public static func path(for update: AgentUpdate, uniqueID: UUID = UUID()) -> String {
        let day = String(update.timestamp.prefix(10))
        return "updates/\(day)/\(update.timestamp.replacingOccurrences(of: ":", with: "-") )-\(uniqueID.uuidString.lowercased()).json"
    }
    static func isImagePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "updates"
            && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }
            && ["jpg", "png"].contains((path as NSString).pathExtension)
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
    let path: String
    public var id: String { boardID + "|" + path }
}

public struct BoardProgressSummary: Sendable, Identifiable, Equatable {
    public let boardID: String
    public let boardName: String
    public let lanes: [String: Int]
    public let latestByCard: [String: AgentUpdate]
    public var id: String { boardID }
}

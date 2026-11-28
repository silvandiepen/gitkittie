import Foundation
import GitKittieKit

/// The fields of a task being written in the new-task sheet that a model may suggest for.
public struct DraftFields: Equatable, Sendable {
    public var title: String
    public var body: String
    public var priority: String
    public var type: String

    public init(title: String = "", body: String = "", priority: String = "", type: String = "") {
        self.title = title
        self.body = body
        self.priority = priority
        self.type = type
    }
}

/// One thing a model proposes. Nothing here has touched the task: it is only applied when
/// the user accepts it (GITKITTIE-152).
public struct DraftSuggestion: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case title, description, priority, type
        /// A further task the text could be split into; accepting creates it as its own task.
        case splitTask
    }

    public let id: UUID
    public let kind: Kind
    /// What would be written: the title, the description, the priority or type id, or a split task's title.
    public let value: String
    /// Only for `.splitTask`: the whole proposed ticket.
    public let ticket: AIGeneratedTicket?

    public init(id: UUID = UUID(), kind: Kind, value: String, ticket: AIGeneratedTicket? = nil) {
        self.id = id
        self.kind = kind
        self.value = value
        self.ticket = ticket
    }
}

/// The suggestions waiting for an answer. A model's draft goes in with `propose`; the
/// fields stay as the user left them until `accept` is called for one suggestion, and
/// `reject` drops one without touching anything. Plain values, so both apps and the
/// tests drive it the same way.
public struct DraftSuggestionSet: Equatable, Sendable {
    public private(set) var items: [DraftSuggestion] = []

    public init() {}

    public var isEmpty: Bool { items.isEmpty }

    /// Propose a drafted ticket for `current`: a suggestion per field that would change
    /// something. A priority or type the board does not know is dropped. Earlier
    /// suggestions of the same kind are replaced (an Enhance run again).
    public mutating func propose(
        _ ticket: AIGeneratedTicket, current: DraftFields, priorities: [String], types: [String]
    ) {
        func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var proposals: [DraftSuggestion] = []
        let title = clean(ticket.title)
        if !title.isEmpty, title != clean(current.title) { proposals.append(.init(kind: .title, value: title)) }
        let description = clean(ticket.description)
        if !description.isEmpty, description != clean(current.body) { proposals.append(.init(kind: .description, value: description)) }
        if let priority = ticket.priority, priorities.contains(priority), priority != current.priority {
            proposals.append(.init(kind: .priority, value: priority))
        }
        if let type = ticket.type, types.contains(type), type != current.type {
            proposals.append(.init(kind: .type, value: type))
        }
        let kinds = Set(proposals.map(\.kind))
        items.removeAll { kinds.contains($0.kind) }
        items += proposals
    }

    /// Propose splitting into these separate tasks, replacing earlier split proposals.
    public mutating func proposeSplit(_ tickets: [AIGeneratedTicket]) {
        items.removeAll { $0.kind == .splitTask }
        items += tickets.filter { !$0.title.isEmpty }.map { .init(kind: .splitTask, value: $0.title, ticket: $0) }
    }

    /// Accept one suggestion: it is written into `fields` and leaves the list. A
    /// description never replaces what the user wrote: it is added under it. For a split
    /// task nothing is written to `fields`; the ticket is returned for the caller to
    /// create. `nil` when `id` is not waiting.
    @discardableResult
    public mutating func accept(_ id: DraftSuggestion.ID, into fields: inout DraftFields) -> AIGeneratedTicket? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let suggestion = items.remove(at: index)
        switch suggestion.kind {
        case .title: fields.title = suggestion.value
        case .description:
            let existing = fields.body.trimmingCharacters(in: .whitespacesAndNewlines)
            fields.body = existing.isEmpty ? suggestion.value : existing + "\n\n" + suggestion.value
        case .priority: fields.priority = suggestion.value
        case .type: fields.type = suggestion.value
        case .splitTask: return suggestion.ticket
        }
        return nil
    }

    /// Reject one suggestion: it leaves the list and nothing is written.
    public mutating func reject(_ id: DraftSuggestion.ID) {
        items.removeAll { $0.id == id }
    }

    public mutating func removeAll() { items = [] }
}

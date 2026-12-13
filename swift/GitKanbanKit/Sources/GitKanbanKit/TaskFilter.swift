import Foundation
import GitKittieKit

// All Tasks filters: what the person asked to see, as plain data (so it can be saved and
// restored), and the engine that applies it to the cards in the local store. Everything runs
// in memory over the store's rows, so a change of filter is instant and works offline.

/// How the due date narrows the list.
public enum DueFilter: String, Codable, CaseIterable, Sendable {
    case overdue, today, thisWeek, none, range
    public var title: String {
        switch self {
        case .overdue: "Overdue"
        case .today: "Due today"
        case .thisWeek: "Due this week"
        case .none: "No due date"
        case .range: "Date range"
        }
    }
}

/// How recently a task changed.
public enum UpdatedFilter: String, Codable, CaseIterable, Sendable {
    case today, week, month
    public var title: String {
        switch self {
        case .today: "Today"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        }
    }
}

public enum TaskSort: String, Codable, CaseIterable, Sendable {
    case priority, due, updated, board
    public var title: String {
        switch self {
        case .priority: "Priority"
        case .due: "Due date"
        case .updated: "Recently updated"
        case .board: "Board"
        }
    }
}

public enum TaskGrouping: String, Codable, CaseIterable, Sendable {
    case board, lane, assignee, priority, none
    public var title: String {
        switch self {
        case .board: "Board"
        case .lane: "Lane"
        case .assignee: "Assignee"
        case .priority: "Priority"
        case .none: "No grouping"
        }
    }
}

/// A property a task can be filtered (and counted) by, with many possible values.
public enum TaskFacet: Hashable, Sendable {
    case board, lane, assignee, priority, type, label, claimedBy
    /// One of the board's own short frontmatter fields (an enumeration such as `severity`).
    case field(String)

    public var title: String {
        switch self {
        case .board: "Board"
        case .lane: "Lane"
        case .assignee: "Assignee"
        case .priority: "Priority"
        case .type: "Type"
        case .label: "Label"
        case .claimedBy: "Picked up by"
        case .field(let key): key.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

public struct TaskFilter: Codable, Equatable, Sendable {
    public static let me = "@me"
    public static let unassigned = "@unassigned"

    public var query = ""
    /// Boards, as "repo|board folder" (`TaskKey.board`).
    public var boards: Set<String> = []
    /// Lane folders as the cards carry them.
    public var lanes: Set<String> = []
    /// Hide what is done: the "open" state.
    public var openOnly = true
    /// `@me`, `@unassigned`, or an assignee as written.
    public var assignees: Set<String> = []
    public var priorities: Set<String> = []
    public var types: Set<String> = []
    public var labels: Set<String> = []
    public var claimedBy: Set<String> = []
    /// Other frontmatter fields: key -> accepted values.
    public var fields: [String: Set<String>] = [:]
    public var due: DueFilter?
    /// `yyyy-MM-dd`, for `.range`.
    public var dueFrom: String?
    public var dueTo: String?
    public var updated: UpdatedFilter?
    /// Picked up by an agent (has a claim that has not run out).
    public var claimed = false
    public var blocked = false
    public var hasOpenReview = false
    public var sort: TaskSort = .priority
    public var group: TaskGrouping = .board

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case query, boards, lanes, openOnly, assignees, priorities, types, labels, claimedBy, fields, due, dueFrom, dueTo
        case updated, claimed, blocked, hasOpenReview, sort, group
    }

    /// Tolerant of a missing key, so a filter saved by an older build still opens.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        query = try c.decodeIfPresent(String.self, forKey: .query) ?? ""
        boards = try c.decodeIfPresent(Set<String>.self, forKey: .boards) ?? []
        lanes = try c.decodeIfPresent(Set<String>.self, forKey: .lanes) ?? []
        openOnly = try c.decodeIfPresent(Bool.self, forKey: .openOnly) ?? true
        assignees = try c.decodeIfPresent(Set<String>.self, forKey: .assignees) ?? []
        priorities = try c.decodeIfPresent(Set<String>.self, forKey: .priorities) ?? []
        types = try c.decodeIfPresent(Set<String>.self, forKey: .types) ?? []
        labels = try c.decodeIfPresent(Set<String>.self, forKey: .labels) ?? []
        claimedBy = try c.decodeIfPresent(Set<String>.self, forKey: .claimedBy) ?? []
        fields = try c.decodeIfPresent([String: Set<String>].self, forKey: .fields) ?? [:]
        due = try c.decodeIfPresent(DueFilter.self, forKey: .due)
        dueFrom = try c.decodeIfPresent(String.self, forKey: .dueFrom)
        dueTo = try c.decodeIfPresent(String.self, forKey: .dueTo)
        updated = try c.decodeIfPresent(UpdatedFilter.self, forKey: .updated)
        claimed = try c.decodeIfPresent(Bool.self, forKey: .claimed) ?? false
        blocked = try c.decodeIfPresent(Bool.self, forKey: .blocked) ?? false
        hasOpenReview = try c.decodeIfPresent(Bool.self, forKey: .hasOpenReview) ?? false
        sort = try c.decodeIfPresent(TaskSort.self, forKey: .sort) ?? .priority
        group = try c.decodeIfPresent(TaskGrouping.self, forKey: .group) ?? .board
    }

    /// The selected values of a facet.
    public func selected(_ facet: TaskFacet) -> Set<String> {
        switch facet {
        case .board: boards
        case .lane: lanes
        case .assignee: assignees
        case .priority: priorities
        case .type: types
        case .label: labels
        case .claimedBy: claimedBy
        case .field(let key): fields[key] ?? []
        }
    }

    public mutating func set(_ facet: TaskFacet, _ values: Set<String>) {
        switch facet {
        case .board: boards = values
        case .lane: lanes = values
        case .assignee: assignees = values
        case .priority: priorities = values
        case .type: types = values
        case .label: labels = values
        case .claimedBy: claimedBy = values
        case .field(let key): fields[key] = values.isEmpty ? nil : values
        }
    }

    /// Whether anything narrows the list: sorting and grouping do not. "Open only" is the
    /// starting point, so only turning it off counts.
    public var isNarrowed: Bool { self != Self.starting(sort: sort, group: group) }

    /// The filter the screen starts from, keeping a sort and a grouping.
    public static func starting(sort: TaskSort = .priority, group: TaskGrouping = .board) -> TaskFilter {
        var filter = TaskFilter()
        filter.sort = sort
        filter.group = group
        return filter
    }

    /// The same filter with sorting and grouping kept and everything else back to the start.
    public func cleared() -> TaskFilter { Self.starting(sort: sort, group: group) }

    /// The facets with something selected, in the order chips are shown.
    public var activeFacets: [TaskFacet] {
        var result: [TaskFacet] = [.board, .lane, .assignee, .priority, .type, .label, .claimedBy].filter { !selected($0).isEmpty }
        result += fields.keys.sorted().filter { !(fields[$0] ?? []).isEmpty }.map(TaskFacet.field)
        return result
    }
}

/// Identifies a card across boards.
public enum TaskKey {
    public static func board(_ card: StoredCard) -> String { card.repo + "|" + card.board }
    public static func card(_ card: StoredCard) -> String { card.repo + "|" + card.path }
    /// A card's identity for review requests: its board and id.
    public static func review(_ card: StoredCard) -> String { card.repo + "|" + card.board + "|" + card.id }
}

/// What the engine needs to know about the moment and the person.
public struct TaskFilterContext: Sendable {
    public var now = Date()
    public var calendar = Calendar.current
    /// The handles that are you.
    public var handles: [String] = []
    /// Board names by `TaskKey.board`, for sorting and grouping.
    public var boardNames: [String: String] = [:]
    /// `TaskKey.review` of cards that are named by a review request with something waiting.
    public var openReviews: Set<String> = []
    /// Cards whose text matched the search words (the store's full-text index), by `TaskKey.card`.
    public var textMatches: Set<String>?

    public init(now: Date = Date(), calendar: Calendar = .current, handles: [String] = [], boardNames: [String: String] = [:],
                openReviews: Set<String> = [], textMatches: Set<String>? = nil) {
        self.now = now
        self.calendar = calendar
        self.handles = handles
        self.boardNames = boardNames
        self.openReviews = openReviews
        self.textMatches = textMatches
    }
}

/// A value of a facet and how many tasks have it.
public struct FacetValue: Identifiable, Equatable, Sendable {
    public var value: String
    public var title: String
    public var count: Int
    public var id: String { value }
}

public struct TaskGroup: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var cards: [StoredCard]
}

public enum TaskFilterEngine {
    // MARK: Reading a card

    public static func isDone(_ card: StoredCard) -> Bool {
        HomeBucketing.isFinished(card) || HomeBucketing.finished.contains(HomeBucketing.normalised(CardHistoryTimeline.laneName(card.lane, [])))
    }

    /// Whether the card holds a claim that has not run out.
    public static func isClaimed(_ card: StoredCard, now: Date) -> Bool {
        guard let owner = card.fields["picked_up_by"], !owner.isEmpty else { return false }
        if let expiry = card.fields["claim_expires_at"], let date = CardDates.date(expiry) { return date > now }
        return true
    }

    public static func isBlocked(_ card: StoredCard) -> Bool {
        if let flag = card.fields["blocked"]?.lowercased(), !flag.isEmpty { return !["false", "no", "0", "none"].contains(flag) }
        return HomeBucketing.normalised(card.status) == "blocked"
    }

    static func cleanHandle(_ text: String) -> String { text.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")).lowercased() }

    /// The values a card has for a facet (what a filter on it matches against).
    public static func values(of facet: TaskFacet, _ card: StoredCard, _ context: TaskFilterContext) -> [String] {
        switch facet {
        case .board: return [TaskKey.board(card)]
        case .lane: return [card.lane]
        case .assignee:
            guard let assignee = card.assignee, !cleanHandle(assignee).isEmpty else { return [TaskFilter.unassigned] }
            return [HomeBucketing.isMine(assignee, handles: context.handles) ? TaskFilter.me : assignee]
        case .priority: return [card.priority.flatMap { $0.isEmpty ? nil : $0 } ?? ""]
        case .type: return card.type.flatMap { $0.isEmpty ? nil : [$0] } ?? []
        case .label: return card.labels
        case .claimedBy:
            guard isClaimed(card, now: context.now), let owner = card.fields["picked_up_by"] else { return [] }
            return [owner]
        case .field(let key): return card.fields[key].flatMap { $0.isEmpty ? nil : [$0] } ?? []
        }
    }

    static func matches(_ facet: TaskFacet, _ card: StoredCard, _ filter: TaskFilter, _ context: TaskFilterContext) -> Bool {
        let wanted = filter.selected(facet)
        if wanted.isEmpty { return true }
        let have = values(of: facet, card, context)
        switch facet {
        case .assignee, .claimedBy, .label, .field, .type:
            let lowered = Set(wanted.map { $0.lowercased() })
            return have.contains { lowered.contains($0.lowercased()) }
        default: return have.contains { wanted.contains($0) }
        }
    }

    static func matchesText(_ card: StoredCard, _ query: String, _ context: TaskFilterContext) -> Bool {
        let text = query.trimmingCharacters(in: .whitespaces).lowercased()
        if text.isEmpty { return true }
        if let matched = context.textMatches, matched.contains(TaskKey.card(card)) { return true }
        let haystack = [card.title, card.id, card.assignee ?? "", card.labels.joined(separator: " "), card.lane,
                        context.boardNames[TaskKey.board(card)] ?? card.board].joined(separator: "\n").lowercased()
        return text.split(separator: " ").allSatisfy { haystack.contains($0) }
    }

    static func matchesDue(_ card: StoredCard, _ filter: TaskFilter, _ context: TaskFilterContext) -> Bool {
        guard let kind = filter.due else { return true }
        let calendar = context.calendar
        let today = calendar.startOfDay(for: context.now)
        let day = HomeBucketing.dueDay(card.due, calendar: calendar)
        switch kind {
        case .none: return day == nil
        case .overdue: return day.map { $0 < today && !isDone(card) } ?? false
        case .today: return day == today
        case .thisWeek:
            let end = calendar.dateInterval(of: .weekOfYear, for: today)?.end ?? calendar.date(byAdding: .day, value: 7, to: today) ?? today
            return day.map { $0 >= today && $0 < end } ?? false
        case .range:
            guard let day else { return false }
            if let from = filter.dueFrom.flatMap({ HomeBucketing.dueDay($0, calendar: calendar) }), day < from { return false }
            if let to = filter.dueTo.flatMap({ HomeBucketing.dueDay($0, calendar: calendar) }), day > to { return false }
            return filter.dueFrom != nil || filter.dueTo != nil
        }
    }

    static func matchesUpdated(_ card: StoredCard, _ filter: TaskFilter, _ context: TaskFilterContext) -> Bool {
        guard let kind = filter.updated else { return true }
        guard let text = card.updatedAt, let date = CardDates.date(text) else { return false }
        let today = context.calendar.startOfDay(for: context.now)
        let days = kind == .today ? 0 : (kind == .week ? 6 : 29)
        return date >= (context.calendar.date(byAdding: .day, value: -days, to: today) ?? today)
    }

    /// Whether a card passes the filter, leaving out the constraint of `ignoring`.
    public static func matches(_ card: StoredCard, _ filter: TaskFilter, _ context: TaskFilterContext, ignoring: TaskFacet? = nil) -> Bool {
        if filter.openOnly && isDone(card) { return false }
        if !matchesText(card, filter.query, context) { return false }
        var facets: [TaskFacet] = [.board, .lane, .assignee, .priority, .type, .label, .claimedBy]
        facets += filter.fields.keys.map(TaskFacet.field)
        for facet in facets where facet != ignoring && !matches(facet, card, filter, context) { return false }
        if !matchesDue(card, filter, context) || !matchesUpdated(card, filter, context) { return false }
        if filter.claimed && !isClaimed(card, now: context.now) { return false }
        if filter.blocked && !isBlocked(card) { return false }
        if filter.hasOpenReview && !context.openReviews.contains(TaskKey.review(card)) { return false }
        return true
    }

    // MARK: Sorting and grouping

    /// Lower is more urgent; no priority goes last.
    public static func priorityRank(_ priority: String?) -> Int {
        let text = (priority ?? "").lowercased().filter { $0.isLetter || $0.isNumber }
        if text.isEmpty { return 99 }
        switch text {
        case "critical", "urgent", "highest", "blocker", "p0": return 0
        case "high", "p1", "major": return 1
        case "medium", "normal", "default", "p2": return 2
        case "low", "p3", "minor": return 3
        case "lowest", "trivial", "p4": return 4
        default:
            if text.hasPrefix("p"), let n = Int(text.dropFirst()) { return n }
            return 50
        }
    }

    public static func sorted(_ cards: [StoredCard], by sort: TaskSort, _ context: TaskFilterContext) -> [StoredCard] {
        func name(_ card: StoredCard) -> String { (context.boardNames[TaskKey.board(card)] ?? card.board).lowercased() }
        func due(_ card: StoredCard) -> Date? { HomeBucketing.dueDay(card.due, calendar: context.calendar) }
        func updated(_ card: StoredCard) -> Date { card.updatedAt.flatMap(CardDates.date) ?? .distantPast }
        func tie(_ a: StoredCard, _ b: StoredCard) -> Bool {
            (a.title.lowercased(), a.id) < (b.title.lowercased(), b.id)
        }
        return cards.sorted { a, b in
            switch sort {
            case .priority:
                let (ra, rb) = (priorityRank(a.priority), priorityRank(b.priority))
                if ra != rb { return ra < rb }
                if updated(a) != updated(b) { return updated(a) > updated(b) }
            case .due:
                switch (due(a), due(b)) {
                case let (x?, y?): if x != y { return x < y }
                case (nil, _?): return false
                case (_?, nil): return true
                case (nil, nil): break
                }
                let (ra, rb) = (priorityRank(a.priority), priorityRank(b.priority))
                if ra != rb { return ra < rb }
            case .updated:
                if updated(a) != updated(b) { return updated(a) > updated(b) }
            case .board:
                if name(a) != name(b) { return name(a) < name(b) }
                let (ra, rb) = (priorityRank(a.priority), priorityRank(b.priority))
                if ra != rb { return ra < rb }
            }
            return tie(a, b)
        }
    }

    static func groupKey(_ card: StoredCard, _ grouping: TaskGrouping, _ context: TaskFilterContext) -> (id: String, title: String, order: String) {
        switch grouping {
        case .none: return ("", "", "")
        case .board:
            let name = context.boardNames[TaskKey.board(card)] ?? card.board
            return (TaskKey.board(card), name, name.lowercased())
        case .lane:
            let name = CardHistoryTimeline.laneName(card.lane, [])
            return (name.lowercased(), name, card.lane.lowercased())
        case .assignee:
            let value = values(of: .assignee, card, context)[0]
            switch value {
            case TaskFilter.me: return (value, "Me", "0")
            case TaskFilter.unassigned: return (value, "Unassigned", "z")
            default: return (value.lowercased(), value, "1" + value.lowercased())
            }
        case .priority:
            let rank = priorityRank(card.priority)
            let title = (card.priority ?? "").isEmpty ? "No priority" : card.priority!.capitalized
            return ((card.priority ?? "").lowercased(), title, String(format: "%03d", rank) + title)
        }
    }

    /// The tasks that pass the filter, sorted and grouped. With no grouping there is one group with an empty title.
    public static func apply(_ cards: [StoredCard], _ filter: TaskFilter, _ context: TaskFilterContext) -> [TaskGroup] {
        let passing = sorted(cards.filter { matches($0, filter, context) }, by: filter.sort, context)
        guard filter.group != .none else { return passing.isEmpty ? [] : [TaskGroup(id: "", title: "", cards: passing)] }
        var groups: [String: (title: String, order: String, cards: [StoredCard])] = [:]
        for card in passing {
            let key = groupKey(card, filter.group, context)
            groups[key.id, default: (key.title, key.order, [])].cards.append(card)
        }
        return groups.sorted { ($0.value.order, $0.key) < ($1.value.order, $1.key) }
            .map { TaskGroup(id: $0.key, title: $0.value.title, cards: $0.value.cards) }
    }

    // MARK: Counts

    /// The values of a facet among the tasks that pass every other constraint, each with its count,
    /// plus any selected value nobody has (so it can be unticked). Biggest first.
    public static func facetValues(_ facet: TaskFacet, _ cards: [StoredCard], _ filter: TaskFilter, _ context: TaskFilterContext) -> [FacetValue] {
        var counts: [String: Int] = [:]
        for card in cards where matches(card, filter, context, ignoring: facet) {
            for value in Set(values(of: facet, card, context)) where !(value.isEmpty && facet != .priority) { counts[value, default: 0] += 1 }
        }
        for value in filter.selected(facet) where counts[value] == nil { counts[value] = 0 }
        func title(_ value: String) -> String {
            switch facet {
            case .board: return context.boardNames[value] ?? value.split(separator: "|").last.map(String.init) ?? value
            case .lane: return CardHistoryTimeline.laneName(value, [])
            case .assignee: return value == TaskFilter.me ? "Me" : (value == TaskFilter.unassigned ? "Unassigned" : value)
            case .priority: return value.isEmpty ? "No priority" : value.capitalized
            default: return value
            }
        }
        return counts.map { FacetValue(value: $0.key, title: title($0.key), count: $0.value) }.sorted {
            switch facet {
            case .assignee:
                func rank(_ v: String) -> Int { v == TaskFilter.me ? 0 : (v == TaskFilter.unassigned ? 2 : 1) }
                if rank($0.value) != rank($1.value) { return rank($0.value) < rank($1.value) }
            case .priority:
                let (a, b) = (priorityRank($0.value), priorityRank($1.value))
                if a != b { return a < b }
            default: break
            }
            if $0.count != $1.count && facet != .lane { return $0.count > $1.count }
            return $0.title.lowercased() < $1.title.lowercased()
        }
    }

    /// Fields of the board's own that look like an enumeration: a few short values over at least two tasks.
    public static func enumerationFields(_ cards: [StoredCard], maxValues: Int = 12) -> [String] {
        let reserved: Set<String> = ["title", "status", "priority", "type", "assignee", "due", "order", "tags", "lane", "epic", "product",
                                     "picked_up_by", "claim_expires_at", "blocked", "body"]
        var seen: [String: Set<String>] = [:]
        for card in cards { for (key, value) in card.fields where !reserved.contains(key) { seen[key, default: []].insert(value) } }
        return seen.filter { $0.value.count >= 2 && $0.value.count <= maxValues }.keys.sorted()
    }

    /// How many tasks have each due bucket among those passing everything else.
    public static func dueCount(_ kind: DueFilter, _ cards: [StoredCard], _ filter: TaskFilter, _ context: TaskFilterContext) -> Int {
        var probe = filter
        probe.due = kind
        probe.dueFrom = nil
        probe.dueTo = nil
        if kind == .range { return 0 }
        return cards.filter { matches($0, probe, context) }.count
    }
}

// MARK: Saved filters

/// A named filter ("smart list").
public struct SavedTaskFilter: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var filter: TaskFilter
    public init(id: UUID = UUID(), name: String, filter: TaskFilter) {
        self.id = id
        self.name = name
        self.filter = filter
    }
}

/// Smart lists and the current filter, kept on this device (UserDefaults).
/// Not synced: a later version can carry the same JSON to iCloud's key-value store.
public struct TaskFilterStorage {
    public static let savedKey = "tasks.savedFilters.v1"
    public static let currentKey = "tasks.allTasks.filter.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func saved() -> [SavedTaskFilter] {
        defaults.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode([SavedTaskFilter].self, from: $0) } ?? []
    }

    private func write(_ list: [SavedTaskFilter]) {
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: Self.savedKey) }
    }

    /// Save `filter` under `name`; a name that is already there is replaced. Returns the saved list.
    @discardableResult
    public func save(_ filter: TaskFilter, named name: String) -> [SavedTaskFilter] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = saved()
        guard !name.isEmpty else { return list }
        var stored = filter
        stored.query = filter.query
        if let index = list.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
            list[index].filter = stored
        } else {
            list.append(SavedTaskFilter(name: name, filter: stored))
        }
        write(list)
        return list
    }

    @discardableResult
    public func remove(_ id: UUID) -> [SavedTaskFilter] {
        let list = saved().filter { $0.id != id }
        write(list)
        return list
    }

    public func current() -> TaskFilter {
        defaults.data(forKey: Self.currentKey).flatMap { try? JSONDecoder().decode(TaskFilter.self, from: $0) } ?? TaskFilter()
    }

    public func setCurrent(_ filter: TaskFilter) {
        if let data = try? JSONEncoder().encode(filter) { defaults.set(data, forKey: Self.currentKey) }
    }
}

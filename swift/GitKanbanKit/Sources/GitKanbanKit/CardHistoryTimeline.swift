import Foundation
import GitKittieKit

// The History of a task (GKT-018): the field changes the store saw (`CardHistoryEntry`) and the
// entries of the task's own activity log, as one list, newest first, grouped by day.

/// One line of a task's history.
public struct HistoryLine: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case change, laneMove, comment }
    public var id: String
    public var kind: Kind
    public var at: Date
    /// "Priority", "Lane", "Description"; empty for a comment.
    public var field: String
    public var old: String?
    public var new: String?
    /// A comment's text.
    public var text: String
    /// Who: the signed-in login for a change made here, the author of an activity entry.
    /// Nil for a change only seen in git.
    public var who: String?

    /// "Priority: P2 → P1", "To do → In Progress", "Set due: Dec 12", a comment's text.
    public var summary: String {
        switch kind {
        case .comment: return text
        case .laneMove: return "\(old ?? "—") → \(new ?? "—")"
        case .change:
            if field == "Description" { return "Description edited" }
            switch (old, new) {
            case (nil, let new?): return "\(field) set: \(new)"
            case (_?, nil): return "\(field) cleared"
            case (let old?, let new?): return "\(field): \(old) → \(new)"
            default: return field
            }
        }
    }
}

/// The lines of one day.
public struct HistoryDay: Identifiable, Equatable, Sendable {
    public var day: Date
    public var lines: [HistoryLine]
    public var id: Date { day }
}

public enum CardHistoryTimeline {
    /// Fields that change as a side effect of others (the lane folder and the rank key) or
    /// that the person never sees as a field.
    static let hidden: Set<String> = ["order", "product", "updated_at"]

    static let names: [String: String] = [
        "title": "Title", "status": "Status", "priority": "Priority", "type": "Type", "epic": "Epic",
        "assignee": "Assignee", "due": "Due", "tags": "Labels", "body": "Description", "lane": "Lane",
    ]

    /// The merged, newest-first lines. `lanes` turns a lane folder ("2. In Progress") into
    /// the lane's name; a folder not in the list loses its numbering prefix.
    public static func lines(changes: [CardHistoryEntry], activity: [CardActivity.Entry], lanes: [Lane] = []) -> [HistoryLine] {
        var result: [HistoryLine] = []
        // A move changes `lane` and `status` together: the lane line says it, the status
        // line would only repeat it.
        let moves = Set(changes.filter { $0.field == "lane" }.map { Int($0.at.timeIntervalSince1970) })
        for (index, change) in changes.enumerated() {
            guard !hidden.contains(change.field) else { continue }
            if change.field == "status", moves.contains(Int(change.at.timeIntervalSince1970)) { continue }
            // A comment lands in the text too: only a change above the log is an edit.
            if change.field == "body",
               CardActivity.split(change.old ?? "").notes == CardActivity.split(change.new ?? "").notes { continue }
            let isLane = change.field == "lane"
            let old = isLane ? change.old.map { laneName($0, lanes) } : change.old
            let new = isLane ? change.new.map { laneName($0, lanes) } : change.new
            result.append(HistoryLine(id: "c\(index)", kind: isLane ? .laneMove : .change, at: change.at,
                                      field: names[change.field] ?? change.field.capitalized, old: shown(old, change.field),
                                      new: shown(new, change.field), text: "", who: change.who.flatMap { $0.isEmpty ? nil : $0 }))
        }
        for entry in activity {
            guard let date = entry.date else { continue }
            result.append(HistoryLine(id: "a\(entry.id)", kind: .comment, at: date, field: "", old: nil, new: nil,
                                      text: entry.text, who: entry.author))
        }
        return result.sorted { $0.at != $1.at ? $0.at > $1.at : $0.id > $1.id }
    }

    /// Days, newest first, each with its lines newest first.
    public static func grouped(_ lines: [HistoryLine], calendar: Calendar = .current) -> [HistoryDay] {
        var order: [Date] = []
        var byDay: [Date: [HistoryLine]] = [:]
        for line in lines.sorted(by: { $0.at > $1.at }) {
            let day = calendar.startOfDay(for: line.at)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(line)
        }
        return order.map { HistoryDay(day: $0, lines: byDay[$0] ?? []) }
    }

    /// "Today", "Yesterday", else "Mon, Nov 30".
    public static func dayTitle(_ day: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        style = style.weekday(.abbreviated).month(.abbreviated).day()
        return day.formatted(style)
    }

    public static func laneName(_ folder: String, _ lanes: [Lane]) -> String {
        if let lane = lanes.first(where: { $0.folder == folder }) { return lane.name }
        // "2. In Progress" → "In Progress"
        var rest = Substring(folder)
        let digits = rest.prefix { $0.isNumber }
        if !digits.isEmpty {
            let after = rest.dropFirst(digits.count).drop { $0 == "." || $0 == "-" || $0 == "_" || $0 == " " }
            if !after.isEmpty { rest = after }
        }
        return String(rest)
    }

    private static func shown(_ value: String?, _ field: String) -> String? {
        guard let value, !value.isEmpty else { return nil }
        if field == "due" { return CardDates.short(value, year: true) ?? value }
        return value
    }
}

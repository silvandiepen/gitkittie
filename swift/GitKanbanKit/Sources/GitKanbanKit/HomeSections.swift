import Foundation
import GitKittieKit

// Home (GKT-018): what needs you across every board, from the local store. Overdue, due this
// week, in progress (yours first), recently changed.

/// A task on Home with what it is shown for.
public struct HomeItem: Identifiable, Equatable, Sendable {
    public var card: StoredCard
    /// The day it is due, in the calendar Home was built with.
    public var dueDay: Date?
    /// Whole days past due (positive) or until due (negative or zero).
    public var daysLate: Int?
    public var isMine: Bool
    public var id: String { card.repo + "|" + card.path }
}

public struct HomeSections: Equatable, Sendable {
    public var overdue: [HomeItem] = []
    public var dueThisWeek: [HomeItem] = []
    public var inProgress: [HomeItem] = []
    public var recentlyChanged: [HomeItem] = []
    public init() {}
    public var isEmpty: Bool { overdue.isEmpty && dueThisWeek.isEmpty && inProgress.isEmpty && recentlyChanged.isEmpty }
}

public enum HomeBucketing {
    /// Statuses of a task that is finished: it never counts as overdue or in progress.
    static let finished: Set<String> = ["done", "closed", "cancelled", "canceled", "shipped", "archived", "completed", "wontfix", "won", "lost"]
    /// Statuses of a task someone is working on.
    static let working: Set<String> = ["inprogress", "doing", "started", "active", "wip"]

    static func normalised(_ status: String?) -> String {
        (status ?? "").lowercased().filter { $0.isLetter || $0.isNumber }
    }
    public static func isFinished(_ card: StoredCard) -> Bool { finished.contains(normalised(card.status)) }
    public static func isInProgress(_ card: StoredCard) -> Bool { working.contains(normalised(card.status)) }

    /// The start of the day a `due` value falls on in `calendar`. A bare day is that day
    /// there; a moment is the day it is in `calendar`'s time zone.
    public static func dueDay(_ due: String?, calendar: Calendar) -> Date? {
        guard let due = due?.trimmingCharacters(in: .whitespaces), due.count >= 10 else { return nil }
        if due.count == 10 {
            let parts = due.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        }
        guard let moment = CardDates.date(due) else { return nil }
        return calendar.startOfDay(for: moment)
    }

    /// Whether `assignee` is one of the handles that are you ("@sil" and "Sil" match "sil").
    public static func isMine(_ assignee: String?, handles: [String]) -> Bool {
        func clean(_ text: String) -> String { text.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")).lowercased() }
        guard let assignee, !clean(assignee).isEmpty else { return false }
        return handles.contains { clean($0) == clean(assignee) }
    }

    /// The four sections. `calendar` decides the day boundaries, the time zone and which day
    /// the week starts on; "this week" runs from today to the end of that calendar week.
    public static func sections(_ cards: [StoredCard], now: Date = Date(), calendar: Calendar = .current,
                                handles: [String] = [], limit: Int = 12, recentDays: Int = 7) -> HomeSections {
        let today = calendar.startOfDay(for: now)
        let weekEnd = calendar.dateInterval(of: .weekOfYear, for: today)?.end
            ?? calendar.date(byAdding: .day, value: 7, to: today) ?? today
        func item(_ card: StoredCard) -> HomeItem {
            let day = dueDay(card.due, calendar: calendar)
            let late = day.flatMap { calendar.dateComponents([.day], from: $0, to: today).day }
            return HomeItem(card: card, dueDay: day, daysLate: late, isMine: isMine(card.assignee, handles: handles))
        }
        var result = HomeSections()
        for card in cards where !isFinished(card) {
            let it = item(card)
            guard let day = it.dueDay else { continue }
            if day < today { result.overdue.append(it) } else if day < weekEnd { result.dueThisWeek.append(it) }
        }
        result.overdue.sort { ($0.dueDay!, $0.card.id) < ($1.dueDay!, $1.card.id) }
        result.dueThisWeek.sort { ($0.dueDay!, $0.card.id) < ($1.dueDay!, $1.card.id) }
        result.inProgress = cards.filter { !isFinished($0) && isInProgress($0) }.map(item).sorted {
            if $0.isMine != $1.isMine { return $0.isMine }
            return ($0.card.updatedAt ?? "") > ($1.card.updatedAt ?? "")
        }
        let since = calendar.date(byAdding: .day, value: -recentDays, to: today) ?? today
        result.recentlyChanged = cards.compactMap { card -> (Date, HomeItem)? in
            guard let text = card.updatedAt, let date = CardDates.date(text), date >= since, date <= now.addingTimeInterval(86_400) else { return nil }
            return (date, item(card))
        }.sorted { $0.0 > $1.0 }.map(\.1)
        result.overdue = Array(result.overdue.prefix(limit))
        result.dueThisWeek = Array(result.dueThisWeek.prefix(limit))
        result.inProgress = Array(result.inProgress.prefix(limit))
        result.recentlyChanged = Array(result.recentlyChanged.prefix(limit))
        return result
    }
}

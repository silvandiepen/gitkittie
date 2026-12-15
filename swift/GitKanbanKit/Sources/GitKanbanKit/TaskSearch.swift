import Foundation
import GitKittieKit

/// How well a task matches what was typed in search, so the best match comes first
/// (GITKITTIE-198). "732" puts ARVIK-732 before a task whose title mentions 732, and that
/// before one that only mentions it in its text; "1732" still matches, after "732" on its own.
public enum TaskSearch {
    /// The score of a task for `query`; `nil` when it does not match at all. Higher is better.
    public static func score(_ card: Card, query: String) -> Int? {
        let f = card.fields
        return score(id: f.id, title: f.title, others: [f.type ?? "", f.assignee ?? ""] + f.tags, body: card.body, query: query)
    }

    /// `cards` that match `query`, best first; ties keep their order.
    public static func ranked<T>(_ items: [T], query: String, card: (T) -> Card) -> [T] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        var scored: [(offset: Int, item: T, score: Int)] = []
        for (offset, item) in items.enumerated() {
            if let score = score(card(item), query: trimmed) { scored.append((offset, item, score)) }
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }
        return scored.map(\.item)
    }

    static func score(id: String, title: String, others: [String], body: String, query raw: String) -> Int? {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return 0 }
        let id = id.lowercased()
        if id == query || isTaskNumber(query, of: id) { return 1000 }
        if id.contains(query) { return 500 }
        let title = title.lowercased()
        if containsWhole(query, in: title) { return 300 }
        if title.contains(query) { return 200 }
        if others.contains(where: { $0.lowercased().contains(query) }) { return 150 }
        let body = body.lowercased()
        if containsWhole(query, in: body) { return 100 }
        if body.contains(query) { return 50 }
        return nil
    }

    /// "732" (or "0732") is the number of "arvik-732".
    static func isTaskNumber(_ query: String, of id: String) -> Bool {
        guard let wanted = Int(query) else { return false }
        let digits = id.reversed().prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count < id.count, let number = Int(String(digits.reversed())) else { return false }
        return number == wanted
    }

    /// `query` in `text` with no letter or digit right before or after it: "732" in
    /// "ARVIK-732 follow-up" but not in "1732".
    static func containsWhole(_ query: String, in text: String) -> Bool {
        var start = text.startIndex
        while let range = text.range(of: query, range: start..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            let edge: (Character?) -> Bool = { $0.map { !$0.isLetter && !$0.isNumber } ?? true }
            if edge(before), edge(after) { return true }
            start = text.index(after: range.lowerBound)
        }
        return false
    }
}

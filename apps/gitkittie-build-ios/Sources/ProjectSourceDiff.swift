import Foundation

struct ProjectSourceDiff: Sendable {
    enum Change: String, Sendable { case unchanged, added, removed }

    struct Line: Identifiable, Sendable {
        let id: Int
        let change: Change
        let text: String
        let oldNumber: Int?
        let newNumber: Int?
    }

    let lines: [Line]

    /// Very large files remain available in the current and previous source editors.
    init?(previous: String, current: String) {
        let old = Self.sourceLines(previous)
        let new = Self.sourceLines(current)
        guard old.count <= 4_000, new.count <= 4_000 else { return nil }
        let changes = new.difference(from: old)
        let removed = Set(changes.removals.compactMap { change -> Int? in
            if case .remove(let offset, _, _) = change { return offset }
            return nil
        })
        let added = Set(changes.insertions.compactMap { change -> Int? in
            if case .insert(let offset, _, _) = change { return offset }
            return nil
        })
        var result: [Line] = []
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < old.count || newIndex < new.count {
            if oldIndex < old.count, removed.contains(oldIndex) {
                result.append(Line(id: result.count, change: .removed, text: old[oldIndex], oldNumber: oldIndex + 1, newNumber: nil))
                oldIndex += 1
            } else if newIndex < new.count, added.contains(newIndex) {
                result.append(Line(id: result.count, change: .added, text: new[newIndex], oldNumber: nil, newNumber: newIndex + 1))
                newIndex += 1
            } else {
                guard oldIndex < old.count, newIndex < new.count, old[oldIndex] == new[newIndex] else { return nil }
                result.append(Line(id: result.count, change: .unchanged, text: new[newIndex], oldNumber: oldIndex + 1, newNumber: newIndex + 1))
                oldIndex += 1
                newIndex += 1
            }
        }
        lines = result
    }

    private static func sourceLines(_ text: String) -> [String] {
        text.isEmpty ? [] : text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }
}

import GitKanbanKit
import GitKittieKit
import SwiftUI

/// Comments typed in a file's field and not sent yet. Any decision on the file (also a bulk
/// one over several selected files, or one made in the full-screen viewer) sends the comment
/// together with the decision, so the agent reads the verdict and what was said with it.
/// Not observed: typing must not redraw anything.
@MainActor
public final class ReviewDraftNotes {
    public static let shared = ReviewDraftNotes()
    private struct Key: Hashable { let ref: ReviewRef; let item: String }
    private var texts: [Key: String] = [:]
    private var clears: [Key: () -> Void] = [:]

    public func set(_ text: String, request: ReviewRequest, item: ReviewItem, clear: @escaping () -> Void) {
        let key = Key(ref: request.ref, item: item.id)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        texts[key] = trimmed.isEmpty ? nil : trimmed
        clears[key] = clear
    }

    public func forget(request: ReviewRequest, item: ReviewItem) {
        let key = Key(ref: request.ref, item: item.id)
        texts[key] = nil
        clears[key] = nil
    }

    /// The trimmed comment typed on this file, or nil.
    public func text(request: ReviewRequest, item: ReviewItem) -> String? {
        texts[Key(ref: request.ref, item: item.id)]
    }

    /// The only typed comment among `ids`: with more than one there is no telling whose it is.
    public func single(request: ReviewRequest, in ids: Set<String>) -> (id: String, text: String)? {
        let found = ids.compactMap { id in texts[Key(ref: request.ref, item: id)].map { (id: id, text: $0) } }
        return found.count == 1 ? found[0] : nil
    }

    /// Empty the file's field (its decision was written or chosen).
    public func clear(request: ReviewRequest, id: String) { clears[Key(ref: request.ref, item: id)]?() }

    /// The given comments, trimmed and without the empty ones, as one comment (nil when none).
    public nonisolated static func combine(_ parts: String?...) -> String? {
        let kept = parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return kept.isEmpty ? nil : kept.joined(separator: "\n\n")
    }
}

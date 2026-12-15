import Foundation
import GitKittieKit

// Every comment in a request in one place: on the request as a whole, then per question,
// check and file. What "Comments" shows, so a comment left earlier is found again even when
// its file is answered and filtered out of view.

/// The comments on one thing in a request.
public struct ReviewCommentThread: Identifiable, Equatable, Sendable {
    public enum Subject: Hashable, Sendable {
        case request
        case item(String)
        case question(String)
        case check(String)

        /// The entry's id in a request's pages (`item:<id>`), `nil` for the request itself.
        public var entryID: String? {
            switch self {
            case .request: return nil
            case .item(let id): return "item:\(id)"
            case .question(let id): return "question:\(id)"
            case .check(let id): return "check:\(id)"
            }
        }
    }

    public var subject: Subject
    /// What it is about: "Whole request", a file's id, a question.
    public var title: String
    public var comments: [ReviewComment]
    /// The file's or check's decision, `nil` for the request and questions.
    public var status: ReviewStatus?

    public var id: Subject { subject }
}

public extension ReviewRequest {
    /// Threads with at least one comment: the request's own first, then questions, checks and
    /// files in the request's order.
    var commentThreads: [ReviewCommentThread] {
        var threads: [ReviewCommentThread] = []
        if !comments.isEmpty { threads.append(.init(subject: .request, title: "Whole request", comments: comments)) }
        for question in questions where !question.comments.isEmpty {
            threads.append(.init(subject: .question(question.id), title: question.question, comments: question.comments))
        }
        for check in checks where !check.comments.isEmpty {
            threads.append(.init(subject: .check(check.id), title: check.id, comments: check.comments, status: check.status))
        }
        for item in items where !item.comments.isEmpty {
            threads.append(.init(subject: .item(item.id), title: item.id, comments: item.comments, status: item.status))
        }
        return threads
    }

    /// Every comment in the request, on anything.
    var commentCount: Int { commentThreads.reduce(0) { $0 + $1.comments.count } }
}

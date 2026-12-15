import GitKanbanKit
import GitKittieKit
import SwiftUI

// Comments, said once for a whole request and found again later. One look for a comment
// wherever it shows (a file's card, a page, the list of every comment), so what the reviewer
// wrote reads as theirs at a glance.

/// One comment: who and when, the text, and a marked-up copy when it has one.
struct ReviewCommentBubble: View {
    let request: ReviewRequest
    let comment: ReviewComment
    /// The file the comment's marked-up copy was drawn on, to compare it with.
    var original: String?
    /// One or two lines only, for a row that points at the comment.
    var compact = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "text.bubble.fill").foregroundStyle(.tint).font(.callout)
            VStack(alignment: .leading, spacing: 3) {
                Text(ReviewDocument.shownText(comment.text, attachment: comment.image))
                    .font(.callout)
                    .lineLimit(compact ? 2 : nil)
                    .fixedSize(horizontal: false, vertical: !compact)
                    .textSelection(.enabled)
                Text("\(comment.by) · \(ReviewFormat.relative(comment.at))")
                    .font(.caption2).foregroundStyle(.secondary)
                if !compact, let image = comment.image {
                    ReviewSavedMarkup(request: request, file: image, original: original)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("reviewCommentBubble")
    }
}

/// The comments of one file, newest last, under its decision: every one of them, or with
/// `compact` only the latest and how many came before.
struct ReviewItemComments: View {
    let request: ReviewRequest
    let item: ReviewItem
    var compact = false

    var body: some View {
        if let latest = item.comments.last {
            VStack(alignment: .leading, spacing: 6) {
                if compact {
                    ReviewCommentBubble(request: request, comment: latest, compact: true)
                    if item.comments.count > 1 {
                        Text("\(item.comments.count - 1) earlier comment\(item.comments.count == 2 ? "" : "s")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(Array(item.comments.enumerated()), id: \.offset) { _, comment in
                        ReviewCommentBubble(request: request, comment: comment,
                                            original: item.kind == .image ? item.file : nil)
                    }
                }
            }
            .accessibilityIdentifier("reviewItemComments")
        }
    }
}

/// A comment on the request as a whole: the ones written so far and a field to add one.
/// Written once on the request, not copied onto each file.
struct ReviewRequestCommentBox: View {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var isEmpty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(request.comments.enumerated()), id: \.offset) { _, comment in
                ReviewCommentBubble(request: request, comment: comment)
            }
            if !model.isReadOnly(request) {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Comment on the whole request…", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($focused)
                        #if os(macOS)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(send)
                        #else
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                        #endif
                        .accessibilityIdentifier("reviewRequestCommentField")
                    // Dictation and Enhance once there is something to work with: the empty
                    // field stays one quiet line.
                    if !isEmpty || focused {
                        WritingTools(text: $draft, identifier: "reviewRequestComment", context: .reviewFeedback)
                    }
                    ReviewCommentSuggestionMenu(suggestions: request.commentSuggestions()) { draft = $0 }
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .disabled(isEmpty || model.isSaving)
                        .accessibilityLabel("Send comment on the request")
                        .accessibilityIdentifier("reviewRequestCommentSend")
                }
            }
        }
    }

    private func send() {
        guard !isEmpty else { return }
        let text = draft
        Task {
            // Cleared once written; a failed write keeps what was typed.
            if await model.comment(request, text: text) { draft = "" }
        }
    }
}

/// Every comment in a request, by what it is about, with the request comment field on top.
/// `open` goes to a file, question or check the comments are on.
struct ReviewAllComments: View {
    @Environment(AppModel.self) private var model
    let ref: ReviewRef
    var open: ((ReviewCommentThread.Subject) -> Void)?

    var body: some View {
        if let request = model.reviewRequest(ref) {
            let threads = request.commentThreads.filter { $0.subject != .request }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("On the whole request", systemImage: "rectangle.stack").font(.headline)
                        ReviewRequestCommentBox(request: request)
                    }
                    if !threads.isEmpty {
                        Divider()
                        ForEach(threads) { thread in
                            VStack(alignment: .leading, spacing: 6) {
                                header(thread)
                                ForEach(Array(thread.comments.enumerated()), id: \.offset) { _, comment in
                                    ReviewCommentBubble(request: request, comment: comment, original: original(thread, in: request))
                                }
                            }
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("reviewAllComments")
        } else {
            ContentUnavailableView("Review not found", systemImage: "questionmark.folder")
        }
    }

    private func header(_ thread: ReviewCommentThread) -> some View {
        HStack(spacing: 8) {
            Text(MarkdownPage.inline(thread.title)).font(.subheadline.weight(.semibold)).lineLimit(2)
            if let status = thread.status {
                Text(status.title).font(.caption2.weight(.bold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Spacer(minLength: 4)
            if let open {
                Button("Show") { open(thread.subject) }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("reviewCommentShow")
            }
        }
    }

    private func original(_ thread: ReviewCommentThread, in request: ReviewRequest) -> String? {
        guard case .item(let id) = thread.subject, let item = request.items.first(where: { $0.id == id }),
              item.kind == .image else { return nil }
        return item.file
    }
}

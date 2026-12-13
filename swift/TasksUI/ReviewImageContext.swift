import GitKanbanKit
import GitKittieKit
import SwiftUI

/// What the review request says about the picture in the enlarged view: its title, question and
/// notes, the item's own note and what was said about it before. It stays beside the picture, so
/// the request can be read again while marking up instead of closing the view to find it.
struct ReviewImageContext: View {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    let item: ReviewItem?

    var body: some View {
        let blocks = ReviewNotes.blocks(request)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.title).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("reviewContextTitle")
                    if let by = request.requestedBy {
                        Text("Requested by \(by)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let question = request.question, !question.isEmpty {
                    section("Question") {
                        Text(MarkdownPage.inline(question))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let note = item?.note, !note.isEmpty {
                    section(item.map { "About \($0.id)" } ?? "About this picture") {
                        Text(MarkdownPage.inline(note))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let item, !item.comments.isEmpty {
                    section("Earlier comments") {
                        ForEach(Array(item.comments.enumerated()), id: \.offset) { _, comment in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(comment.by) · \(comment.at)").font(.caption).foregroundStyle(.secondary)
                                if !comment.text.isEmpty {
                                    Text(ReviewDocument.shownText(comment.text, attachment: comment.image)).fixedSize(horizontal: false, vertical: true)
                                }
                                if let image = comment.image {
                                    ReviewSavedMarkup(request: request, file: image, original: item.file)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                if !blocks.isEmpty {
                    section("Notes") { ReviewNotesRows(blocks: blocks[...]) }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .reviewImages(model: model, request: request, maxPixel: 700)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reviewContext")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            content()
        }
        .font(.callout)
    }
}

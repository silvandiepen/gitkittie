import GitKanbanKit
import GitKittieKit
import SwiftUI

/// One file at a time, as large as the window allows (GITKITTIE-197): approve and the next
/// waiting file takes its place; when the request has nothing left waiting, the next waiting
/// request opens by itself. Questions and checks stay in the list view: they are answered there.
///
/// ⌘↩ approves, ← and → step through what is waiting, Esc goes back to the list.
struct ReviewBigView: View {
    @Environment(AppModel.self) private var model
    let ref: ReviewRef
    /// Opens the next request with something waiting; `nil` when there is none.
    let nextRequest: (() -> Void)?
    let close: () -> Void

    /// The file on screen; the first waiting one when unset or no longer waiting.
    @State private var current: String?
    @State private var note = ""
    @State private var changeSheet: ReviewCommentRequest?
    @State private var isSending = false
    @FocusState private var noteFocused: Bool

    var body: some View {
        if let request = model.reviewRequest(ref) {
            let waiting = waitingItems(request)
            let item = waiting.first { $0.id == current } ?? waiting.first
            VStack(spacing: 0) {
                topBar(request, waiting: waiting, item: item)
                if let item {
                    stage(request, item: item)
                    if let text = item.note?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        Text(text)
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: 760).lineLimit(4)
                            .padding(.horizontal, 24).padding(.bottom, 10)
                    }
                    if model.isReadOnly(request) {
                        Text(model.readOnlyNotice(request) ?? "This request is read-only for you.")
                            .font(.callout).foregroundStyle(.secondary).padding(.bottom, 20)
                    } else {
                        decisionBar(request, item: item, waiting: waiting)
                    }
                } else {
                    finished(request)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sheet(item: $changeSheet) { ReviewCommentSheet(request: $0) }
            .onKeyPress(.leftArrow) { step(-1, waiting); return noteFocused ? .ignored : .handled }
            .onKeyPress(.rightArrow) { step(1, waiting); return noteFocused ? .ignored : .handled }
            .onExitCommand { if noteFocused { noteFocused = false } else { close() } }
            .onChange(of: item?.id) { _, _ in note = "" }
        } else {
            ContentUnavailableView("Request not found", systemImage: "questionmark.square.dashed")
        }
    }

    /// Files waiting for an answer, in the order the list shows them (answers held to send
    /// together count as answered).
    private func waitingItems(_ request: ReviewRequest) -> [ReviewItem] {
        request.groups.flatMap(\.items).filter { model.shownStatus(request, $0) == .pending }
    }

    private func group(of item: ReviewItem, in request: ReviewRequest) -> ReviewGroup? {
        request.groups.first { $0.items.contains { $0.id == item.id } }
    }

    // MARK: Parts

    private func topBar(_ request: ReviewRequest, waiting: [ReviewItem], item: ReviewItem?) -> some View {
        HStack(spacing: 12) {
            Button { close() } label: { Label("List", systemImage: "square.grid.2x2") }
                .help("Back to the list (Esc)")
            VStack(alignment: .leading, spacing: 1) {
                Text(request.title).font(.headline).lineLimit(1)
                if let item {
                    let position = (waiting.firstIndex { $0.id == item.id } ?? 0) + 1
                    Text("\(position) of \(waiting.count) waiting · \((item.file as NSString).lastPathComponent)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            if item != nil {
                Button { step(-1, waiting) } label: { Image(systemName: "chevron.left") }
                    .disabled(waiting.count < 2).help("Previous waiting file (←)")
                Button { step(1, waiting) } label: { Image(systemName: "chevron.right") }
                    .disabled(waiting.count < 2).help("Skip to the next waiting file (→)")
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    /// The picture, as large as the space allows.
    @ViewBuilder private func stage(_ request: ReviewRequest, item: ReviewItem) -> some View {
        Group {
            if item.kind == .image {
                ReviewImage(request: request, file: item.file, maxPixel: 2800)
            } else if let preview = item.preview {
                ReviewImage(request: request, file: preview, maxPixel: 2800)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc").font(.system(size: 54)).foregroundStyle(.tertiary)
                    Text((item.file as NSString).lastPathComponent).font(.title3)
                    Text("This file has no picture to show. Open it from the list.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .id(item.id)
        .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24).padding(.bottom, 14)
        .animation(.easeOut(duration: 0.2), value: item.id)
    }

    private func decisionBar(_ request: ReviewRequest, item: ReviewItem, waiting: [ReviewItem]) -> some View {
        let pick = group(of: item, in: request).map { $0.pickOne && $0.items.count > 1 } ?? false
        return HStack(spacing: 10) {
            TextField("Comment (optional)", text: $note)
                .textFieldStyle(.roundedBorder)
                .focused($noteFocused)
                .frame(maxWidth: 360)
            Button(role: .destructive) { decide(request, item, .rejected, waiting) } label: {
                Label("Reject", systemImage: "xmark")
            }
            .tint(.red)
            Button { askChanges(request, item, waiting) } label: {
                Label("Changes", systemImage: "pencil")
            }
            .tint(.orange)
            Button { pick ? pickThis(request, item, waiting) : decide(request, item, .approved, waiting) } label: {
                Label(pick ? "Pick This" : "Approve", systemImage: "checkmark")
                    .frame(minWidth: 90)
            }
            .buttonStyle(.borderedProminent).tint(.green)
            .keyboardShortcut(.return, modifiers: .command)
            .help(pick ? "Pick this one (⌘↩)" : "Approve and go to the next (⌘↩)")
        }
        .controlSize(.large)
        .disabled(isSending)
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(.bar)
    }

    /// Nothing waits in this request: send answers that are held, else go on to the next request.
    @ViewBuilder private func finished(_ request: ReviewRequest) -> some View {
        let held = model.heldCount(request)
        VStack(spacing: 14) {
            Image(systemName: "checkmark.seal.fill").font(.system(size: 48)).foregroundStyle(.green)
            Text("Every file in this request is answered").font(.title3.weight(.semibold))
            if held > 0 {
                Button { send(request) } label: { Label("Send \(held) Answer\(held == 1 ? "" : "s")", systemImage: "paperplane.fill") }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(isSending)
            } else if let nextRequest {
                Text("Opening the next request…").font(.callout).foregroundStyle(.secondary)
                    .task(id: ref) {
                        try? await Task.sleep(for: .milliseconds(700))
                        guard !Task.isCancelled else { return }
                        nextRequest()
                    }
            } else {
                Text("Nothing else is waiting.").font(.callout).foregroundStyle(.secondary)
                Button("Back to the List") { close() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

    private func step(_ by: Int, _ waiting: [ReviewItem]) {
        guard !noteFocused, waiting.count > 1 else { return }
        let index = waiting.firstIndex { $0.id == current } ?? 0
        current = waiting[(index + by + waiting.count) % waiting.count].id
    }

    /// The waiting file after `item`, so the view goes on from where it was.
    private func following(_ item: ReviewItem, _ waiting: [ReviewItem]) -> String? {
        guard let index = waiting.firstIndex(where: { $0.id == item.id }), waiting.count > 1 else { return nil }
        return waiting[(index + 1) % waiting.count].id
    }

    private var typedNote: String? {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func decide(_ request: ReviewRequest, _ item: ReviewItem, _ status: ReviewStatus, _ waiting: [ReviewItem],
                        comment: String? = nil) {
        let next = following(item, waiting)
        let comment = comment ?? typedNote
        isSending = true
        Task {
            if await model.submitDecision(request, item: item, status: status, comment: comment) {
                note = ""
                current = next
            }
            isSending = false
        }
    }

    private func pickThis(_ request: ReviewRequest, _ item: ReviewItem, _ waiting: [ReviewItem]) {
        let next = following(item, waiting)
        isSending = true
        Task {
            if await model.submitPick(request, item: item, comment: typedNote) {
                note = ""
                current = next
            }
            isSending = false
        }
    }

    /// Changes needs a message: the one typed, or the message sheet.
    private func askChanges(_ request: ReviewRequest, _ item: ReviewItem, _ waiting: [ReviewItem]) {
        if typedNote != nil { decide(request, item, .changesRequested, waiting); return }
        changeSheet = ReviewCommentRequest(
            purpose: .changes(files: 1), subject: item.id,
            suggestions: request.commentSuggestions(excluding: item),
            send: { text in decide(request, item, .changesRequested, waiting, comment: text) })
    }

    private func send(_ request: ReviewRequest) {
        isSending = true
        Task {
            _ = await model.sendHeldAnswers(request)
            isSending = false
        }
    }
}

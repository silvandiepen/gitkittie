import GitKanbanKit
import GitKittieKit
import SwiftUI

// A question in a review request, answered in place. Shared by the Mac and iPhone apps: the
// question as a heading with its Markdown detail, every option a full-width row (a radio
// circle for one answer, a checkbox for several), "Other" with a text field where the agent
// allows it, an optional comment, and Answer. Once answered it shows what was chosen, by
// whom and when, and Change Answer until the agent has acted on it.

struct ReviewQuestionView: View {
    @Environment(AppModel.self) private var model
    /// The request the question belongs to: its folder holds the question's and the
    /// options' pictures, and the pictures in the question's Markdown.
    let request: ReviewRequest
    let question: ReviewQuestion
    /// A write is under way: the buttons wait.
    var isSaving = false
    /// Writes the answer (option ids in option order, an own answer, a comment); returns
    /// whether it was written.
    let onAnswer: (_ choices: [String], _ other: String?, _ comment: String?) async -> Bool
    /// After an answer was written, e.g. to move on to the next question.
    var onAnswered: (() -> Void)?
    /// The request has several things to answer: Answer chooses (the shared Send Answer
    /// button writes), and the choice shows here as chosen, not sent.
    var holds = false
    /// The answer chosen and not sent yet.
    var held: HeldQuestionAnswer?
    /// Takes the chosen answer back.
    var onClearHeld: (() -> Void)?

    @State private var editing = false
    @State private var expanded = false
    @State private var choices: Set<String> = []
    @State private var otherOn = false
    @State private var otherText = ""
    @State private var comment = ""
    @State private var submitting = false
    @State private var enlarged: EnlargedImage?
    @FocusState private var otherFocused: Bool

    /// Choosing, rather than looking at an answer.
    private var isOpen: Bool { (!question.isAnswered && held == nil) || editing }
    /// What the options show when not choosing: the chosen answer, else the written one.
    private var shownChoices: [String] { held?.choices ?? question.answer }
    private var shownOther: String? { held != nil ? held?.other : question.answerOther }
    private var heldText: String {
        let labels = (held?.choices ?? []).compactMap { id in question.options.first { $0.id == id }?.label }
        let parts = labels + [held?.other].compactMap { $0 }
        return parts.isEmpty ? "Answer chosen" : parts.joined(separator: ", ")
    }
    private var single: Bool { question.select == .one }
    private var ownAnswer: String { otherText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSubmit: Bool {
        if otherOn && ownAnswer.isEmpty { return false }
        return !choices.isEmpty || otherOn
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !isOpen { answeredSummary }
            if !isOpen, !expanded, held != nil { heldActions }
            if isOpen || expanded {
                if isOpen { heading } else { supportingMaterial }
                options
                if isOpen { answerControls } else { answeredLine }
                if !question.comments.isEmpty { comments }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: held) { _, now in
            // The chosen answer was cleared from outside (Clear): start the choosing again.
            if now == nil, !editing {
                choices = []
                otherOn = false
                otherText = ""
                comment = ""
            }
        }
        .reviewImages(model: model, request: request)
        #if os(macOS)
        .reviewImageWindow($enlarged, title: "Review Image") { shown in
            EnlargedReviewImage(request: request, question: question, image: shown)
        }
        #else
        .fullScreenCover(item: $enlarged) { shown in
            EnlargedReviewImage(request: request, question: question, image: shown)
        }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reviewQuestion-\(question.id)")
    }

    // MARK: Parts

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(question.question)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(single ? "Choose one" : "Choose any that apply")
                .font(.subheadline).foregroundStyle(.secondary)
            supportingMaterial
        }
    }

    @ViewBuilder private var supportingMaterial: some View {
        if let detail = question.detail {
            MarkdownPage(markdown: detail).padding(.top, 4)
        }
        if let file = question.image {
            Button { enlarged = EnlargedImage(file: file, label: question.imageAlt ?? question.question) } label: {
                ReviewImage(request: request, file: file, maxPixel: 1400)
                    .frame(maxWidth: .infinity, maxHeight: 320)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityLabel(question.imageAlt ?? question.question)
            .accessibilityHint("Enlarges the picture")
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("reviewQuestionImage-\(question.id)")
        }
    }

    private var answeredSummary: some View {
        Button { expanded.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: held != nil ? ReviewHeldStyle.symbol : "checkmark.circle.fill")
                    .foregroundStyle(held != nil ? ReviewHeldStyle.color : Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(question.question)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(expanded ? nil : 2)
                    Text(held != nil ? heldText : (question.answerText ?? "Answered"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(expanded ? nil : 1)
                }
                Spacer(minLength: 8)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(expanded ? "Collapses the answer" : "Expands the answer")
        .accessibilityIdentifier("reviewAnsweredSummary-\(question.id)")
    }

    private var options: some View {
        VStack(spacing: 0) {
            ForEach(Array(question.options.enumerated()), id: \.element.id) { index, option in
                if index > 0 { divider }
                row(label: option.label, detail: option.detail, image: option.image,
                    imageAlt: option.imageAlt, selected: isChosen(option.id),
                    identifier: "reviewOption-\(question.id)-\(option.id)") { toggle(option.id) }
            }
            if question.allowsOther {
                if !question.options.isEmpty { divider }
                otherRow
            }
        }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
    }

    private var divider: some View {
        Rectangle().fill(Theme.stroke).frame(height: 1).padding(.leading, 48)
    }

    /// One option: its mark, its label in body weight and what it means below. The chosen
    /// ones have a tinted fill.
    private func row(label: String, detail: String?, image: String? = nil, imageAlt: String? = nil, selected: Bool,
                     identifier: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Button(action: action) {
                HStack(alignment: .top, spacing: 12) {
                    mark(selected)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(label).font(.body).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail {
                            Text(MarkdownPage.inline(detail))
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 14).padding(.trailing, image == nil ? 14 : 8).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(isOpen && !isSaving)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(isOpen ? (single ? "Chooses this answer" : "Adds or removes this answer") : "")
            .accessibilityIdentifier(identifier)
            if let image {
                // A button of its own beside the choice: enlarging never chooses.
                Button { enlarged = EnlargedImage(file: image, label: imageAlt ?? label) } label: {
                    ReviewImage(request: request, file: image, maxPixel: 480)
                        .frame(width: 96, height: 96)
                        .background(Theme.window, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.stroke))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 14).padding(.vertical, 12)
                .accessibilityLabel(imageAlt ?? label)
                .accessibilityHint("Enlarges the picture")
                .accessibilityIdentifier("\(identifier)-image")
            }
        }
        // An explicit rectangle: a plain colour fills the button's own rounded shape on iOS 26.
        .background(Rectangle().fill(selected ? Theme.accent.opacity(0.16) : Color.clear))
        .opacity(!isOpen && !selected ? 0.6 : 1)
    }

    private func mark(_ selected: Bool) -> some View {
        let symbol = single ? (selected ? "largecircle.fill.circle" : "circle") : (selected ? "checkmark.square.fill" : "square")
        return Image(systemName: symbol)
            .font(.title3)
            .foregroundStyle(selected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
            .frame(width: 22)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var otherRow: some View {
        let selected = isOpen ? otherOn : shownOther != nil
        VStack(alignment: .leading, spacing: 0) {
            row(label: "Other", detail: isOpen ? nil : shownOther, selected: selected,
                identifier: "reviewOption-\(question.id)-other") { toggleOther() }
            if isOpen && otherOn {
                WritingTools(text: $otherText, identifier: "reviewOtherAnswer")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                TextField("Your answer", text: $otherText, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($otherFocused)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Theme.window, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.leading, 48).padding(.trailing, 14).padding(.bottom, 12)
                    .background(Rectangle().fill(Theme.accent.opacity(0.16)))
                    .accessibilityIdentifier("reviewOtherField-\(question.id)")
            }
        }
    }

    private var answerControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            WritingTools(text: $comment, identifier: "reviewQuestionComment", context: .reviewFeedback)
                .frame(maxWidth: .infinity, alignment: .trailing)
            TextField("Comment for the agent (optional)", text: $comment, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.stroke))
                .accessibilityIdentifier("reviewQuestionComment-\(question.id)")
            if holds {
                // Choosing is the answer: it is held as you go, and the shared Send Answer
                // button sends it. Done folds the question up.
                if canSubmit {
                    Button("Done") { finishChoosing() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("reviewQuestionDone-\(question.id)")
                }
            } else {
                HStack(spacing: 10) {
                    Button { submit() } label: {
                        Group {
                            if submitting {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(editing ? "Save Answer" : "Answer")
                            }
                        }
                        .font(.body.weight(.semibold))
                        .frame(minWidth: 96, minHeight: 22)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .disabled(!canSubmit || isSaving || submitting)
                    .accessibilityIdentifier("reviewAnswerButton-\(question.id)")
                    if editing {
                        Button("Cancel") { editing = false; comment = "" }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .onChange(of: otherText) { _, _ in syncHold() }
        .onChange(of: comment) { _, _ in syncHold() }
    }

    /// The clear and change buttons of a chosen answer, under its compact line.
    private var heldActions: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            if let onClearHeld {
                Button("Clear", action: onClearHeld)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("reviewClearAnswer-\(question.id)")
            }
            Button("Change") { startEditing() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("reviewChangeAnswer-\(question.id)")
        }
    }

    /// Holds what is chosen now (or takes the hold back when nothing is chosen). Only in a
    /// request with several things to answer, where choosing is the answer.
    @discardableResult
    private func syncHold() -> Task<Bool, Never>? {
        guard holds, isOpen else { return nil }
        editing = true
        guard canSubmit else {
            onClearHeld?()
            return nil
        }
        let picked = question.options.map(\.id).filter(choices.contains)
        let own = otherOn ? ownAnswer : nil
        let note = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return Task { await onAnswer(picked, own, note.isEmpty ? nil : note) }
    }

    private func finishChoosing() {
        editing = false
        expanded = false
        onAnswered?()
    }

    private var answeredLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label {
                Text(held != nil ? "Chosen, not sent yet" : answeredText)
            } icon: {
                Image(systemName: held != nil ? ReviewHeldStyle.symbol : "checkmark.circle.fill")
                    .foregroundStyle(held != nil ? ReviewHeldStyle.color : Theme.accent)
            }
            .font(.subheadline).foregroundStyle(.secondary)
            .accessibilityIdentifier("reviewAnswered-\(question.id)")
            Spacer(minLength: 8)
            if held != nil {
                if let onClearHeld {
                    Button("Clear", action: onClearHeld)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("reviewClearAnswer-\(question.id)")
                }
                Button("Change") { startEditing() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("reviewChangeAnswer-\(question.id)")
            } else if question.handledAt == nil {
                Button("Change Answer") { startEditing() }
                    .buttonStyle(.bordered)
                    .disabled(isSaving)
                    .accessibilityIdentifier("reviewChangeAnswer-\(question.id)")
            }
        }
    }

    private var answeredText: String {
        var text = "Answered"
        if let by = question.answeredBy { text += " by \(by)" }
        if let at = question.answeredAt { text += ", \(ReviewFormat.relative(at))" }
        if question.handledAt != nil { text += ". The agent has acted on it." }
        return text
    }

    private var comments: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(question.comments.enumerated()), id: \.offset) { _, comment in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(comment.by) · \(ReviewFormat.relative(comment.at))").font(.caption).foregroundStyle(.secondary)
                    Text(comment.text).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let image = comment.image {
                        ReviewSavedMarkup(request: request, file: image)
                    }
                }
            }
        }
    }

    // MARK: Choosing

    private func isChosen(_ id: String) -> Bool {
        isOpen ? choices.contains(id) : shownChoices.contains(id)
    }

    private func toggle(_ id: String) {
        if single {
            choices = [id]
            otherOn = false
            otherFocused = false
        } else if choices.contains(id) {
            choices.remove(id)
        } else {
            choices.insert(id)
        }
        guard holds else { return }
        syncHold()
        // One answer to choose: choosing it is the answer, and the question folds up.
        if single { finishChoosing() }
    }

    private func toggleOther() {
        if single {
            choices = []
            otherOn = true
        } else {
            otherOn.toggle()
        }
        otherFocused = otherOn
        syncHold()
    }

    private func startEditing() {
        choices = Set(shownChoices)
        otherOn = shownOther != nil
        otherText = shownOther ?? ""
        comment = held?.comment ?? ""
        editing = true
    }

    private func submit() {
        guard canSubmit else { return }
        let picked = question.options.map(\.id).filter(choices.contains)
        let own = otherOn ? ownAnswer : nil
        let note = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        submitting = true
        Task {
            let written = await onAnswer(picked, own, note.isEmpty ? nil : note)
            submitting = false
            if written {
                editing = false
                expanded = false
                comment = ""
                onAnswered?()
            }
        }
    }
}


/// A question's or option's picture shown large.
struct EnlargedImage: Identifiable {
    let file: String
    let label: String
    var id: String { file }
}

private struct EnlargedReviewImage: View {
    @Environment(\.dismiss) private var presentationDismiss
    #if os(macOS)
    @Environment(\.reviewImageWindow) private var imageWindow
    #endif

    private var dismiss: ReviewImageDismiss {
        #if os(macOS)
        ReviewImageDismiss(presentation: presentationDismiss, window: imageWindow)
        #else
        ReviewImageDismiss(presentation: presentationDismiss)
        #endif
    }
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    let question: ReviewQuestion
    let image: EnlargedImage
    @State private var markingUp = false
    @State private var zoom = ReviewImageZoom()
    @State private var picture: ReviewMarkupImage?
    @State private var loadFailed = false

    var body: some View {
        if markingUp {
            ReviewImageFeedback(request: request, question: question, image: image, picture: picture, zoom: zoom)
        } else {
            VStack(spacing: 12) {
                HStack {
                    Button("Done") { dismiss() }
                    Text(image.label).font(.headline).lineLimit(1)
                    Spacer()
                    if picture != nil { ReviewImageZoomControls(zoom: $zoom) }
                    Button("Mark Up", systemImage: "pencil.tip") { markingUp = true }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("openQuestionMarkup")
                }
                if let picture {
                    ReviewMarkupViewport(image: picture, zoom: $zoom)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    Group {
                        if loadFailed {
                            Label("Couldn’t load the image", systemImage: "photo.badge.exclamationmark")
                        } else {
                            ProgressView("Loading image…")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding()
            .background(Theme.window)
            .task {
                if let data = await model.assetData(request, file: image.file) {
                    picture = await ReviewMarkupImage.decode(data)
                }
                loadFailed = picture == nil
            }
            #if os(macOS)
            .frame(minWidth: 620, idealWidth: 820, minHeight: 470, idealHeight: 670)
            #endif
        }
    }
}

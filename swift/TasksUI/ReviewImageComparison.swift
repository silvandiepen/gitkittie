import GitKanbanKit
import GitKittieKit
import SwiftUI

struct ReviewImagePair: Identifiable {
    let before: String?
    let after: String
    var beforeLabel = "Before"
    var afterLabel = "After"
    /// The review item the picture belongs to: when set, the enlarged view offers its decisions.
    var itemID: String?
    var id: String { after }
}

extension View {
    /// `onDecided` hears of a decision made in the enlarged view, with the request as it was before.
    func reviewImagePair(_ pair: Binding<ReviewImagePair?>, request: ReviewRequest,
                         onDecided: @escaping (ReviewStatus, ReviewRequest) -> Void = { _, _ in }) -> some View {
        #if os(macOS)
        reviewImageWindow(pair, title: "Compare Images") {
            ReviewImageComparison(request: request, pair: $0, onDecided: onDecided)
        }
        #else
        fullScreenCover(item: pair) { ReviewImageComparison(request: request, pair: $0, onDecided: onDecided) }
        #endif
    }

    /// The mark-up editor in front of the enlarged view: its own window on the Mac, a cover on iPhone.
    fileprivate func reviewMarkupCover<Content: View>(isPresented: Binding<Bool>,
                                                      @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(macOS)
        reviewImageWindow(isPresented: isPresented, title: "Mark Up", content: content)
        #else
        fullScreenCover(isPresented: isPresented, content: content)
        #endif
    }
}

struct ReviewSavedMarkup: View {
    let request: ReviewRequest
    let file: String
    var original: String?
    @State private var pair: ReviewImagePair?

    var body: some View {
        if ReviewDocument.isEditedCopy(file) {
            // An edited copy of a text file (ReviewDocument): its changes show on the document itself.
            Label("Edited copy, shown as changes on the document", systemImage: "pencil.and.list.clipboard")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            picture
        }
    }

    private var picture: some View {
        Button {
            pair = ReviewImagePair(before: original, after: file, beforeLabel: "Original", afterLabel: "Marked Up")
        } label: {
            ReviewImage(request: request, file: file, maxPixel: 900)
                .frame(maxHeight: 180)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .padding(7)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .padding(5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open saved markup")
        .accessibilityIdentifier("openSavedReviewMarkup")
        .help("Open saved markup")
        .reviewImagePair($pair, request: request)
    }
}

struct ReviewImageComparison: View {
    private enum Mode: String, CaseIterable {
        case markUp = "Mark Up"
        case toggle = "Toggle"
        case sideBySide = "Side by Side"
        case overlay = "Overlay"
        case wipe = "Wipe"
    }

    @Environment(AppModel.self) private var model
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
    let request: ReviewRequest
    let pair: ReviewImagePair
    var onDecided: (ReviewStatus, ReviewRequest) -> Void = { _, _ in }
    @State private var commenting: ReviewCommentRequest?
    @State private var deciding = false
    /// Something is drawn on the picture: the reply is then a changes reply with the drawing.
    @State private var drawn = false
    /// What is typed in the picture's note: Accept and Reject send it as a comment with them.
    @State private var typedNote = ""
    /// Bumped to have the mark-up send its drawing and note.
    @State private var sendFeedback = 0
    /// The request as it was when Changes was chosen (for Undo in the full-screen viewer).
    @State private var snapshot: ReviewRequest?
    @State private var before: ReviewMarkupImage?
    @State private var after: ReviewMarkupImage?
    @State private var loaded = false
    @State private var zoom = ReviewImageZoom()
    /// The mode picked last, kept for the next picture that is opened.
    @AppStorage("reviewComparisonMode") private var rememberedMode = ""
    /// Changes was chosen from a comparison mode: the canvas shows for this picture only.
    @State private var changesCanvas = false
    @State private var mix = 0.5
    @State private var showingBefore = false
    /// The request's context beside the picture (a sheet on the phone).
    @AppStorage("reviewImageContextOpen") private var contextOpen = true
    @State private var contextSheet = false

    /// A picture that can be decided on opens as the drawing canvas: drawing works at once.
    private var mode: Mode {
        if changesCanvas, canMarkUp { return .markUp }
        if let remembered = Mode(rawValue: rememberedMode), canMarkUp || remembered != .markUp { return remembered }
        return canMarkUp ? .markUp : .sideBySide
    }
    private var modeBinding: Binding<Mode> { Binding(get: { mode }, set: { changesCanvas = false; rememberedMode = $0.rawValue }) }
    private var canMarkUp: Bool { decidable?.kind == .image }
    private var modes: [Mode] { Mode.allCases.filter { canMarkUp || $0 != .markUp } }
    private var marksUp: Bool { canMarkUp && mode == .markUp }

    /// What the picture's context menu adds at the end: the file's link and, where the picture can be
    /// decided on, the same answers as the bar below.
    private var menuFooter: AnyView {
        AnyView(Group {
            ReviewFileLinkButtons(request: liveRequest, file: pair.after)
            if let item = decidable {
                Divider()
                let sendsDrawing = drawn && marksUp
                Button(isChoice(item) ? "Pick This" : "Accept", systemImage: "checkmark") { Task { await decide(item, .approved) } }
                    .disabled(sendsDrawing || deciding || model.isSaving)
                Button("Request Changes", systemImage: "pencil") { askChanges(item) }
                    .disabled(deciding || model.isSaving)
                Button("Reject", systemImage: "xmark") { Task { await decide(item, .rejected) } }
                    .disabled(deciding || model.isSaving)
            }
        })
    }

    /// The drawing canvas: the picture, the tools and the optional note.
    @ViewBuilder private func markUp(_ item: ReviewItem, picture: ReviewMarkupImage?) -> some View {
        ReviewImageFeedback(request: liveRequest, item: item, picture: picture, drawn: $drawn,
                            sendRequest: $sendFeedback, typedNote: $typedNote, hidesComment: decidable != nil, zoom: $zoom) {
            decided(.changesRequested, before: snapshot ?? liveRequest)
        }
        .menuFooter(menuFooter)
    }

    /// The context panel sits beside the picture on the Mac; on the phone it is a sheet.
    private var inlineContext: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            HStack(spacing: 0) {
                content
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if inlineContext, contextOpen {
                    Divider()
                    sidePanel.frame(width: 300)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Beside the picture the decisions live in the panel; without it they sit along the bottom.
            if !(inlineContext && contextOpen) { decisionBar(inPanel: false) }
        }
        .background(Theme.window)
        #if os(macOS)
        // With the Review panel open the window must hold the canvas column and the 300 pt panel.
        .frame(minWidth: inlineContext && contextOpen ? 940 : 620, idealWidth: 1040,
               minHeight: 470, idealHeight: 710)
        #else
        .sheet(isPresented: $contextSheet) {
            NavigationStack {
                ReviewImageContext(request: liveRequest, item: decidable ?? pair.itemID.flatMap { id in liveRequest.items.first { $0.id == id } })
                    .navigationTitle("Review")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { contextSheet = false } } }
            }
            .presentationDetents([.height(220), .medium, .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        #endif
        .background {
            // View menu equivalents, one place for every mode: Fit, Actual Size, the Review panel.
            Group {
                Button("Fit") { zoom.preset = .fit; zoom.offset = .zero }.keyboardShortcut("0", modifiers: .command)
                Button("Actual Size") { zoom.preset = .actual; zoom.offset = .zero }.keyboardShortcut("1", modifiers: .command)
                Button("Review Panel") { toggleContext() }.keyboardShortcut("i", modifiers: [.command, .option])
            }
            .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
        .sheet(item: $commenting) { ReviewCommentSheet(request: $0) }
        .task {
            async let baseline = picture(pair.before)
            async let revision = picture(pair.after)
            (before, after) = await (baseline, revision)
            loaded = true
        }
    }

    private func toggleContext() {
        if inlineContext { contextOpen.toggle() } else { contextSheet.toggle() }
    }

    /// The panel's item, whether or not the reviewer may decide on it.
    private var contextItem: ReviewItem? {
        pair.itemID.flatMap { id in liveRequest.items.first { $0.id == id } }
    }

    /// The comment is always beside the picture while it can be decided on, in every mode: in the Review panel
    /// when that is open, else in one row above the decision bar. One `typedNote` for all modes.
    private var commentInPanel: Bool { inlineContext && contextOpen && decidable != nil }

    private var composerTools: some View {
        HStack(spacing: 8) {
            if let item = decidable {
                ReviewCommentSuggestionMenu(suggestions: liveRequest.commentSuggestions(excluding: item)) { typedNote = $0 }
            }
            WritingTools(text: $typedNote, identifier: "changeComment", context: .reviewFeedback)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var composerPrompt: String { marksUp ? "Optional with drawing" : "Optional comment, sent with your answer" }

    private var panelComposer: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Dictation, Enhance and suggestions sit above, so the field gets the panel's full width.
            HStack(spacing: 8) {
                Text("Comment").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                composerTools
            }
            TextField(composerPrompt, text: $typedNote, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("changeCommentField")
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    /// Panel closed (and on the phone): one row above the decisions.
    private var rowComposer: some View {
        HStack(alignment: .center, spacing: 8) {
            TextField(composerPrompt, text: $typedNote, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("changeCommentField")
            composerTools
        }
    }

    private var sidePanel: some View {
        VStack(spacing: 0) {
            ReviewImageContext(request: liveRequest, item: contextItem)
            if commentInPanel { panelComposer }
            decisionBar(inPanel: true)
        }
        .background(.background.opacity(0.4))
    }

    // MARK: Top bar

    /// The one bar: close, what is shown and where it stands, the mode, the one zoom, the panel.
    private var topBar: some View {
        VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 10) {
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
            VStack(alignment: .leading, spacing: 0) {
                Text(contextItem?.id ?? pair.afterLabel).font(.headline)
                    .lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
                if !compactBar { statusLine }
            }
            .frame(minWidth: 60, alignment: .leading)
            Spacer(minLength: 8)
            if before != nil, after != nil {
                ViewThatFits(in: .horizontal) {
                    modePicker.pickerStyle(.segmented).fixedSize()
                    modePicker.pickerStyle(.menu).fixedSize()
                }
            }
            if canZoom {
                ReviewImageZoomControls(zoom: $zoom)
            }
            Button {
                toggleContext()
            } label: {
                Label("Review", systemImage: inlineContext ? "sidebar.trailing" : "text.alignleft")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("Show or hide the request (Option-Command-I)")
            .accessibilityIdentifier("reviewContextToggle")
        }
        // On a phone the bar has no room under the name: the status gets its own line below it.
        if compactBar { statusLine }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var compactBar: Bool { sizeClass == .compact }
    #else
    private var compactBar: Bool { false }
    #endif

    /// Where the item stands, on one line: the full words, then the status alone, then the icon.
    @ViewBuilder private var statusLine: some View {
        if let item = contextItem {
            let shown = model.shownStatus(liveRequest, item)
            if shown != .pending {
                let held = model.isHeld(liveRequest, item)
                ViewThatFits(in: .horizontal) {
                    Label(held ? ReviewHeldStyle.pillTitle(shown) : shown.title, systemImage: Self.symbol(shown)).fixedSize()
                    if held { Label(shown.title, systemImage: Self.symbol(shown)).fixedSize() }
                    Image(systemName: Self.symbol(shown)).fixedSize()
                }
                .lineLimit(1)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Self.tint(shown))
                .accessibilityIdentifier("reviewEnlargedStatus")
            }
        }
    }

    private var canZoom: Bool { after != nil }

    private var modePicker: some View {
        Picker("Comparison Mode", selection: modeBinding) {
            ForEach(modes, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden()
        .accessibilityIdentifier("reviewComparisonMode")
        // Leaving the canvas would lose the drawing: it stays until sent or undone.
        .disabled(drawn)
        .onChange(of: mode) { zoom.offset = .zero }
    }

    @ViewBuilder private var content: some View {
        VStack(spacing: 8) {
            if let before, let after {
                if marksUp, let item = decidable {
                    markUp(item, picture: after)
                } else if mode == .toggle {
                    let current = showingBefore ? pair.beforeLabel : pair.afterLabel
                    let alternate = showingBefore ? pair.afterLabel : pair.beforeLabel
                    HStack {
                        Text(current)
                            .font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("reviewComparisonCurrent")
                        Spacer()
                        Button("Show \(alternate)", systemImage: "arrow.left.arrow.right") {
                            showingBefore.toggle()
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("reviewComparisonToggle")
                    }
                    ReviewMarkupViewport(image: showingBefore ? before : after, zoom: $zoom,
                                         accessibilityTitle: current,
                                         onTap: { showingBefore.toggle() }, menuFooter: menuFooter)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else if mode == .sideBySide {
                    HStack(spacing: 8) {
                        pane(before, title: pair.beforeLabel, keyboard: false)
                        pane(after, title: pair.afterLabel)
                    }
                } else {
                    ReviewMarkupViewport(image: before, zoom: $zoom, comparisonImage: after,
                                         imageNames: (pair.beforeLabel, pair.afterLabel),
                                         comparisonOpacity: mode == .overlay ? mix : 1,
                                         wipe: mode == .wipe ? mix : nil,
                                         accessibilityTitle: "Before and after", menuFooter: menuFooter)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    HStack {
                        Text(pair.beforeLabel)
                        Slider(value: $mix, in: 0...1)
                            .accessibilityLabel(mode == .overlay ? "After image opacity" : "Wipe position")
                        Text(pair.afterLabel)
                    }
                    .font(.subheadline)
                }
            } else if let after {
                if pair.before != nil {
                    Label("Couldn’t load the before image", systemImage: "photo.badge.exclamationmark")
                }
                if let item = decidable, canMarkUp {
                    markUp(item, picture: after)
                } else {
                    pane(after, title: pair.afterLabel)
                }
            } else {
                Group {
                    if loaded {
                        Label("Couldn’t load the image", systemImage: "photo.badge.exclamationmark")
                    } else {
                        ProgressView("Loading images…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func pane(_ image: ReviewMarkupImage, title: String, keyboard: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.subheadline.weight(.semibold))
            ReviewMarkupViewport(image: image, zoom: $zoom, handlesKeyboard: keyboard, accessibilityTitle: title,
                                 menuFooter: menuFooter)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Deciding

    private var liveRequest: ReviewRequest { model.reviewRequest(request.ref) ?? request }

    /// The item the pair is the picture of, as it stands now, while the user may decide on it.
    private var decidable: ReviewItem? {
        guard let id = pair.itemID, !model.isReadOnly(liveRequest) else { return nil }
        return liveRequest.items.first { $0.id == id }
    }

    /// One of several options of which one is to be picked: Accept picks it, as the list does.
    private func isChoice(_ item: ReviewItem) -> Bool {
        guard let group = item.group else { return false }
        let members = liveRequest.items.filter { $0.group == group }
        return members.count > 1 && members.contains(where: \.pickOne)
    }

    private static func tint(_ status: ReviewStatus) -> Color {
        switch status {
        case .pending: return .secondary
        case .approved: return .green
        case .rejected: return .red
        case .changesRequested: return .orange
        case .acknowledged: return .teal
        }
    }

    private static func symbol(_ status: ReviewStatus) -> String {
        switch status {
        case .pending: return "circle.dashed"
        case .approved: return "checkmark.circle.fill"
        case .rejected: return "xmark.circle.fill"
        case .changesRequested: return "pencil.circle.fill"
        case .acknowledged: return "eye.circle.fill"
        }
    }

    /// Accept, Request Changes, Reject: in the panel beside the picture, or along the bottom when the
    /// panel is closed. The item's name and status are in the top bar, once.
    @ViewBuilder private func decisionBar(inPanel: Bool) -> some View {
        if let item = decidable {
            let choice = isChoice(item)
            VStack(spacing: 8) {
                if !inPanel { rowComposer }
                if let message = model.errorMessage {
                    Text(message).font(.footnote).foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("reviewEnlargedError")
                }
                // A drawing makes the reply a changes reply: Accept would throw it away, so it waits
                // until the drawing is undone, and says so.
                let sendsDrawing = drawn && marksUp
                if sendsDrawing {
                    Text("Accept is off while the picture has a drawing. Undo the drawing to accept.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("reviewEnlargedAcceptHint")
                }
                let layout = inPanel ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    decisionButton(item, choice ? "Pick This" : "Accept", "checkmark", .approved, tint: .green,
                                   identifier: "reviewEnlargedAccept", prominent: !sendsDrawing,
                                   disabled: sendsDrawing)
                    decisionButton(item, sendsDrawing ? "Send Drawing as Changes" : "Request Changes", "pencil",
                                   .changesRequested, tint: .orange,
                                   identifier: "reviewEnlargedChanges", prominent: sendsDrawing)
                    decisionButton(item, "Reject", "xmark", .rejected, tint: .red,
                                   identifier: "reviewEnlargedReject")
                }
                if deciding || model.isSaving { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 8)
            .background(.bar)
            .disabled(deciding || model.isSaving)
        }
    }

    private static func shortTitle(_ title: String) -> String {
        switch title {
        case "Request Changes": return "Changes"
        case "Send Drawing as Changes": return "Send Drawing"
        default: return title
        }
    }

    private func decisionButton(_ item: ReviewItem, _ title: String, _ symbol: String, _ status: ReviewStatus,
                                tint: Color, identifier: String, prominent: Bool = false,
                                disabled: Bool = false) -> some View {
        let selected = model.shownStatus(liveRequest, item) == status
        return Button {
            if status == .changesRequested { askChanges(item) } else { Task { await decide(item, status) } }
        } label: {
            // The full words when they fit, else the short ones ("Changes"), never cut off.
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: symbol).fixedSize()
                Label(Self.shortTitle(title), systemImage: symbol).fixedSize()
                Image(systemName: symbol).fixedSize()
            }
                .font(.callout.weight(prominent || selected ? .semibold : .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(selected ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(prominent ? 0.28 : 0.12)),
                            in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }

    /// Changes needs a message: a picture sends what is drawn (or written) on it; anything else
    /// gets the comment sheet.
    private func askChanges(_ item: ReviewItem) {
        snapshot = liveRequest
        if item.kind == .image {
            let written = ReviewDraftNotes.combine(typedNote, ReviewDraftNotes.shared.text(request: liveRequest, item: item)) != nil
            if marksUp, drawn || ReviewDraftNotes.combine(typedNote) != nil {
                // The canvas has a drawing or a note: this click sends it.
                sendFeedback += 1
            } else if written {
                // A comment is already typed (on the card): it says what to change, as it does for
                // Accept and Reject. No drawing to upload, so no trip to the canvas first.
                Task { await decide(item, .changesRequested) }
            } else if marksUp {
                sendFeedback += 1   // shows "Draw on the picture or write a note first."
            } else {
                // From a comparison mode with nothing to send, Changes opens the canvas.
                changesCanvas = true
            }
            return
        }
        let before = liveRequest
        commenting = ReviewCommentRequest(
            purpose: .changes(files: 1), subject: item.id,
            suggestions: before.commentSuggestions(excluding: item),
            send: { text in Task { await decide(item, .changesRequested, comment: text) } })
    }

    private func decide(_ item: ReviewItem, _ status: ReviewStatus, comment: String? = nil) async {
        guard !deciding else { return }
        deciding = true
        defer { deciding = false }
        let before = liveRequest
        let written: Bool
        // A note typed on the picture goes with the decision instead of being dropped.
        let note = ReviewDraftNotes.combine(comment ?? typedNote, ReviewDraftNotes.shared.text(request: before, item: item))
        if status == .approved, isChoice(item) {
            written = await model.submitPick(before, item: item, comment: note)
        } else {
            written = await model.submitDecision(before, item: item, status: status, comment: note)
        }
        if written {
            ReviewDraftNotes.shared.clear(request: before, id: item.id)
            typedNote = ""
            decided(status, before: before)
        }
    }

    /// Saved: tell the screen behind and close.
    private func decided(_ status: ReviewStatus, before: ReviewRequest) {
        onDecided(status, before)
        dismiss()
    }

    private func picture(_ file: String?) async -> ReviewMarkupImage? {
        guard let file, let data = await model.assetData(request, file: file) else { return nil }
        return await ReviewMarkupImage.decode(data)
    }
}

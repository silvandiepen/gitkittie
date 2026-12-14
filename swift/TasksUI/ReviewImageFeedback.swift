import GitKanbanKit
import GitKittieKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Image markup on a review item or a picture attached to a question.
struct ReviewImageFeedback: View {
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
    private let item: ReviewItem?
    private let question: ReviewQuestion?
    private let file: String
    private let title: String
    private let didSend: () -> Void
    /// Set when the mark-up sits inside the enlarged view: no bars of its own, the enlarged view's
    /// decision bar sends it. `drawn` tells that bar whether anything is drawn; a change of
    /// `sendRequest` sends the drawing (and the note) as a changes reply.
    private let embedded: Bool
    private let drawn: Binding<Bool>?
    private let sendRequest: Binding<Int>?
    /// What is typed in the note, for the enlarged view's other decisions: Accept and Reject
    /// send it along as a comment instead of dropping it.
    private let typedNote: Binding<String>?
    /// The enlarged view shows the comment composer itself (in its side panel): no row under the canvas.
    private let hidesComment: Bool
    /// Link and verdict actions the enlarged view adds to the end of the picture's context menu.
    private var menuFooter: AnyView?
    /// The enlarged view's one zoom control, when the mark-up sits inside it: the toolbar here then
    /// has no zoom buttons of its own.
    private var sharedZoom: Binding<ReviewImageZoom>?
    private var zoomBinding: Binding<ReviewImageZoom> { sharedZoom ?? $zoom }
    /// Set when the mark-up is on a still frame of a review video: the marks belong to the video
    /// annotation being drawn, which keeps them, writes the note and sends.
    private var frameMarks: Binding<[ReviewMarkupItem]>?

    func menuFooter(_ footer: AnyView?) -> Self {
        var copy = self
        copy.menuFooter = footer
        return copy
    }

    init(request: ReviewRequest, item: ReviewItem, didSend: @escaping () -> Void = {}) {
        self.request = request
        self.item = item
        question = nil
        file = item.file
        title = item.id
        self.didSend = didSend
        embedded = false
        drawn = nil
        sendRequest = nil
        typedNote = nil
        hidesComment = false
    }

    /// The mark-up inside the enlarged view of a picture, ready to draw on.
    init(request: ReviewRequest, item: ReviewItem, picture: ReviewMarkupImage?, drawn: Binding<Bool>,
         sendRequest: Binding<Int>, typedNote: Binding<String>? = nil, hidesComment: Bool = false, zoom: Binding<ReviewImageZoom>? = nil,
         didSend: @escaping () -> Void) {
        sharedZoom = zoom
        self.request = request
        self.item = item
        question = nil
        file = item.file
        title = item.id
        self.didSend = didSend
        embedded = true
        self.drawn = drawn
        self.sendRequest = sendRequest
        self.typedNote = typedNote
        self.hidesComment = hidesComment
        _picture = State(initialValue: picture)
    }

    /// The mark-up on a still frame of a review video, for one annotation: its marks go to
    /// `marks` as they change. No comment row and nothing sent from here.
    init(request: ReviewRequest, item: ReviewItem, frame: ReviewMarkupImage, marks: Binding<[ReviewMarkupItem]>) {
        self.request = request
        self.item = item
        question = nil
        file = item.file
        title = item.id
        didSend = {}
        embedded = true
        drawn = nil
        sendRequest = nil
        typedNote = nil
        hidesComment = true
        frameMarks = marks
        _picture = State(initialValue: frame)
        _marks = State(initialValue: marks.wrappedValue)
    }

    init(request: ReviewRequest, question: ReviewQuestion, image: EnlargedImage,
         picture: ReviewMarkupImage? = nil, zoom: ReviewImageZoom = ReviewImageZoom()) {
        self.request = request
        item = nil
        self.question = question
        file = image.file
        title = image.label
        didSend = {}
        embedded = false
        drawn = nil
        sendRequest = nil
        typedNote = nil
        hidesComment = false
        _picture = State(initialValue: picture)
        _zoom = State(initialValue: zoom)
    }

    @State private var picture: ReviewMarkupImage?
    @State private var loadFailed = false
    @State private var marks: [ReviewMarkupItem] = []
    @State private var undoStack: [[ReviewMarkupItem]] = []
    @State private var redoStack: [[ReviewMarkupItem]] = []
    @State private var draft: ReviewMarkupItem?
    @State private var selected: UUID?
    @State private var gesture: MarkupGesture?
    @State private var gestureSnapshot: [ReviewMarkupItem]?
    @State private var eraserAt: CGPoint?
    /// Points on screen per pixel of the image, to keep hit areas the same size at every zoom.
    @State private var viewScale: CGFloat = 1
    @State private var markupID = UUID()
    @State private var zoom = ReviewImageZoom()
    @State private var tool = ReviewMarkupTool.pen
    @State private var shape = ReviewMarkupTool.rectangle
    /// The ink used last, kept for the next image.
    @AppStorage("reviewMarkupInk") private var inkName = ReviewMarkupColor.red.rawValue
    @State private var weight = ReviewMarkupWeight.regular
    @State private var entry: TextEntry?
    @State private var entryText = ""
    @State private var saving = false
    @State private var failure: String?
    @State private var ownNote = ""
    /// The enlarged view passes its own note in, so one text drives every decision; otherwise it is local.
    private var noteBinding: Binding<String> { typedNote ?? $ownNote }
    private var note: String { noteBinding.wrappedValue }
    @FocusState private var noteFocused: Bool
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var compactWidth: Bool { sizeClass == .compact }
    #else
    private var compactWidth: Bool { false }
    #endif

    /// What a drag that started on the picture is doing.
    private enum MarkupGesture {
        case draw
        case erase(last: CGPoint)
        /// Moving a mark; `original` is how it was where the drag began.
        case move(UUID, original: ReviewMarkupItem, startedSelected: Bool)
        case resize(UUID)
        /// Dragging one end of a line, arrow or box.
        case reshape(UUID, end: Int)
        /// Down on a mark that is not selected: a tap selects it, a drag draws as the tool would.
        case pending(UUID?)
        case create
    }

    /// Typing for a label or a pin: new at a spot, or editing one.
    private enum TextEntry: Equatable {
        case newLabel(CGPoint), newPin(CGPoint), edit(UUID)
    }

    private var color: ReviewMarkupColor { ReviewMarkupColor(rawValue: inkName) ?? .red }
    private var document: ReviewMarkupDocument { ReviewMarkupDocument(items: marks) }
    private var imageSize: CGSize {
        picture.map { CGSize(width: $0.pixelSize.width, height: $0.pixelSize.height) } ?? .zero
    }
    private var selectedItem: ReviewMarkupItem? { marks.first { $0.id == selected } }
    private var eraserReach: CGFloat { 0.012 }

    private var canSend: Bool {
        !saving && (!marks.isEmpty || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                #if os(macOS)
                if !embedded {
                    HStack {
                        cancelButton
                        Spacer()
                        Text(title).font(.headline).lineLimit(1)
                        Spacer()
                        sendButton.buttonStyle(.borderedProminent)
                    }
                }
                #endif
                if let picture {
                    markupToolbar
                    ReviewMarkupViewport(image: picture, zoom: zoomBinding, marks: marks, draft: draft, selected: selected,
                                         eraser: eraserAt.map { ($0, eraserReach) },
                                         panning: tool == .hand, onDraw: draw, cancelDraw: cancelGesture, onMultiTap: multiTap,
                                         onScale: { viewScale = max(0.0001, $0) },
                                         selectionControls: { anchor, viewport in
                                             AnyView(ReviewSelectionPlacement(anchor: anchor) { floatingBar }
                                                .frame(width: viewport.width, height: viewport.height))
                                         },
                                         onSelectMark: { selected = $0 },
                                         onEditMark: { selected = $0; beginEdit($0) },
                                         onDeleteMark: { delete($0) },
                                         menuExtras: { spot in AnyView(annotationMenu(spot)) },
                                         menuFooter: menuFooter)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else if loadFailed {
                    Label("Couldn’t load the image", systemImage: "photo.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("Loading image…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !document.pins.isEmpty, frameMarks == nil { pinList }
                if !hidesComment {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(compactWidth ? "Comment" : "Comment (optional with drawing)", text: noteBinding, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                        .focused($noteFocused)
                        .accessibilityIdentifier("changeCommentField")
                    WritingTools(text: noteBinding, identifier: "changeComment", context: .reviewFeedback)
                    ReviewCommentSuggestionMenu(suggestions: request.commentSuggestions(excluding: item)) { noteBinding.wrappedValue = $0 }
                }
                }
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(.red)
                }
            }
            .padding(embedded ? 0 : 16)
            #if os(iOS)
            .navigationTitle("Mark Up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .cancellationAction) { cancelButton }
                    ToolbarItem(placement: .confirmationAction) { sendButton }
                }
            }
            .toolbar(embedded ? .hidden : .automatic, for: .navigationBar)
            #endif
        }
        .onChange(of: marks.isEmpty, initial: true) { _, empty in drawn?.wrappedValue = !empty }
        .onChange(of: marks) { _, now in frameMarks?.wrappedValue = now }
        .onChange(of: sendRequest?.wrappedValue) { Task { await send() } }
        #if os(macOS)
        // Embedded in the compare viewer the host sizes the window; a minimum here would push
        // the canvas wider than its column and shove the Review panel off the window's edge.
        .frame(minWidth: embedded ? nil : 620, idealWidth: embedded ? nil : 820,
               minHeight: embedded ? nil : 470, idealHeight: embedded ? nil : 670)
        #endif
        #if os(macOS)
        .onChange(of: saving, initial: true) { imageWindow?.allowsClose = !saving }
        #else
        .interactiveDismissDisabled(saving)
        #endif
        .alert(entryTitle, isPresented: Binding(get: { entry != nil }, set: { if !$0 { entry = nil } })) {
            TextField(entryPrompt, text: $entryText)
                .accessibilityIdentifier("reviewMarkupText")
            Button("Cancel", role: .cancel) {}
            Button(entryButton) { confirmEntry() }
        }
        .task {
            guard picture == nil else { return }
            if let data = await model.assetData(request, file: file) {
                picture = await ReviewMarkupImage.decode(data)
            }
            loadFailed = picture == nil
        }
    }

    private var cancelButton: some View {
        Button("Cancel") { dismiss() }
            .disabled(saving)
            .shortcut(.escape, modifiers: [], enabled: selected == nil)
            .accessibilityIdentifier("changeCommentCancel")
    }

    private var sendButton: some View {
        Button(item == nil ? "Send Feedback" : "Ask Changes") { Task { await send() } }
            .disabled(!canSend)
            .accessibilityIdentifier("changeCommentSend")
    }

    private var markupToolbar: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    drawingTools
                    toolbarDivider
                    swatches
                    styleTools
                    Spacer(minLength: 0)
                    historyTools
                    if sharedZoom == nil {
                        toolbarDivider
                        ReviewImageZoomControls(zoom: $zoom)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        drawingTools
                        Spacer(minLength: 0)
                        historyTools
                    }
                    Divider()
                    HStack(spacing: 10) {
                        swatches
                        styleTools
                        Spacer(minLength: 0)
                        if sharedZoom == nil { ReviewImageZoomControls(zoom: $zoom) }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .disabled(saving)
    }

    private var toolbarDivider: some View { Divider().frame(height: 22) }

    private var drawingTools: some View {
        HStack(spacing: 4) {
            toolButton(.hand)
            toolButton(.pen)
            toolButton(.eraser)
            toolButton(.text)
            toolButton(.pin)
            Menu {
                ForEach(ReviewMarkupTool.shapes, id: \.self) { choice in
                    Button(choice.title, systemImage: choice.symbol) { shape = choice; select(choice) }
                }
            } label: {
                Image(systemName: shape.symbol)
                    .frame(minWidth: 29, minHeight: 34)
                    .background(ReviewMarkupTool.shapes.contains(tool) ? Color.accentColor.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Shapes")
            .accessibilityIdentifier("reviewToolShapes")
            .help("Shapes")
        }
        .fixedSize()
    }

    private func toolButton(_ choice: ReviewMarkupTool) -> some View {
        Button { select(choice) } label: {
            Image(systemName: choice.symbol)
                .frame(minWidth: 32, minHeight: 34)
                .foregroundStyle(tool == choice ? Color.accentColor : Color.primary)
                .background(tool == choice ? Color.accentColor.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(choice.title)
        .accessibilityAddTraits(tool == choice ? .isSelected : [])
        .accessibilityIdentifier("reviewTool-\(choice.rawValue)")
        .help(choice.title)
    }

    /// Good, Bad and Note in one tap. The glyphs keep the meaning when colour is not enough.
    private var swatches: some View {
        HStack(spacing: 6) {
            ForEach(ReviewMarkupColor.Meaning.allCases, id: \.self) { meaning in
                let current = color == meaning.ink
                Button { setColor(meaning.ink) } label: {
                    Image(systemName: meaning.glyph)
                        .font(.system(size: 12, weight: .heavy))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(meaning.ink.color, in: Circle())
                        .overlay { Circle().strokeBorder(Color.primary, lineWidth: current ? 2.5 : 0) }
                        .padding(2)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(meaning.title), \(meaning.ink.rawValue)")
                .accessibilityAddTraits(current ? .isSelected : [])
                .accessibilityIdentifier("reviewInk-\(meaning.title.lowercased())")
                .help("\(meaning.title) (\(meaning.ink.rawValue))")
            }
        }
        .fixedSize()
    }

    private var styleTools: some View {
        HStack(spacing: 4) {
            Menu {
                Picker("Ink Color", selection: Binding(get: { color }, set: { setColor($0) })) {
                    ForEach(ReviewMarkupColor.allCases, id: \.self) { ink in
                        Label {
                            Text(ink.rawValue.capitalized)
                        } icon: {
                            Image(systemName: "circle.fill").foregroundStyle(ink.color)
                        }
                        .tag(ink)
                    }
                }
            } label: {
                Circle().fill(color.color).frame(width: 17, height: 17)
                    .overlay { Circle().strokeBorder(.primary.opacity(0.25)) }
            }
            .accessibilityLabel("Ink Color")
            .accessibilityValue(color.rawValue.capitalized)
            .help("Ink Color")

            ReviewWeightPicker(selection: $weight)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var historyTools: some View {
        HStack(spacing: 4) {
            Button("Undo", systemImage: "arrow.uturn.backward") { undo() }
                .disabled(undoStack.isEmpty)
                .shortcut("z", modifiers: .command, enabled: !noteFocused)
                .accessibilityIdentifier("reviewMarkupUndo")
                .help("Undo (Command-Z)")
            Button("Redo", systemImage: "arrow.uturn.forward") { redo() }
                .disabled(redoStack.isEmpty)
                .shortcut("z", modifiers: [.command, .shift], enabled: !noteFocused)
                .accessibilityIdentifier("reviewMarkupRedo")
                .help("Redo (Shift-Command-Z)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .fixedSize()
    }

    /// The controls that float next to the selected mark: edit, colour, size, delete.
    @ViewBuilder
    private var floatingBar: some View {
        if let item = selectedItem {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { barContent(item) }
                VStack(spacing: 6) { barContent(item) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .menuStyle(.borderlessButton)
            .controlSize(.regular)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.15)) }
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            .fixedSize()
            .disabled(saving)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Selected mark")
            .accessibilityIdentifier("reviewSelectionBar")
        }
    }

    @ViewBuilder
    private func barContent(_ item: ReviewMarkupItem) -> some View {
        if item.kind == .text || item.kind == .pin {
            Button("Edit", systemImage: "pencil") { beginEdit(item.id) }
                .accessibilityIdentifier("reviewMarkupEdit")
                .help(item.kind == .pin ? "Edit the note" : "Edit the text")
        }
        HStack(spacing: 4) {
            ForEach(ReviewMarkupColor.Meaning.allCases, id: \.self) { meaning in
                let current = item.color == meaning.ink.rawValue
                Button { recolor(item.id, meaning.ink) } label: {
                    Image(systemName: meaning.glyph)
                        .font(.system(size: 11, weight: .heavy))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(meaning.ink.color, in: Circle())
                        .overlay { Circle().strokeBorder(Color.primary, lineWidth: current ? 2.5 : 0) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(meaning.title), \(meaning.ink.rawValue)")
                .accessibilityAddTraits(current ? .isSelected : [])
                .accessibilityIdentifier("reviewSelectionInk-\(meaning.title.lowercased())")
                .help("\(meaning.title) (\(meaning.ink.rawValue))")
            }
            Menu {
                Picker("Colour", selection: Binding(get: { ReviewMarkupColor(rawValue: item.color) ?? .red },
                                                    set: { recolor(item.id, $0) })) {
                    ForEach(ReviewMarkupColor.allCases, id: \.self) { ink in
                        Label {
                            Text(ink.rawValue.capitalized)
                        } icon: {
                            Image(systemName: "circle.fill").foregroundStyle(ink.color)
                        }
                        .tag(ink)
                    }
                }
            } label: {
                Image(systemName: "paintpalette")
            }
            .accessibilityLabel("Colour")
            .accessibilityIdentifier("reviewSelectionColor")
            .help("More colours")
        }
        .fixedSize()
        if item.kind == .text {
            Button("Smaller", systemImage: "textformat.size.smaller") { resize(item.id, by: 1 / 1.25) }
                .disabled(item.size <= ReviewMarkupItem.sizeRange.lowerBound)
                .accessibilityIdentifier("reviewLabelSmaller")
            Button("Larger", systemImage: "textformat.size.larger") { resize(item.id, by: 1.25) }
                .disabled(item.size >= ReviewMarkupItem.sizeRange.upperBound)
                .accessibilityIdentifier("reviewLabelLarger")
        } else if item.kind != .pin {
            ReviewWeightPicker(selection: Binding(get: { ReviewMarkupWeight(rawValue: item.weight) ?? .regular },
                                                  set: { reweight(item.id, $0) }),
                               identifier: "reviewSelectionWeight")
        }
        Button("Delete", systemImage: "trash", role: .destructive) { delete(item.id) }
            .shortcut(.delete, modifiers: [], enabled: !noteFocused && entry == nil)
            .accessibilityIdentifier("reviewMarkupDelete")
            .help("Delete (Delete key)")
        Button("Done", systemImage: "checkmark") { selected = nil }
            .shortcut(.escape, modifiers: [], enabled: !noteFocused && entry == nil)
            .accessibilityIdentifier("reviewSelectionDone")
            .help("Deselect (Escape)")
    }

    // MARK: Context menu

    /// Right-click or long press on the picture: a comment or label at that spot, or, on a mark,
    /// what the selection bar does to it. They go through the same history as the tools.
    @ViewBuilder private func annotationMenu(_ spot: ReviewPointerSpot) -> some View {
        let here = spot.normalized
        let hit = here.flatMap { topItem(at: $0) }
        if let hit {
            if hit.kind == .text || hit.kind == .pin {
                Button("Edit", systemImage: "pencil") { selected = hit.id; beginEdit(hit.id) }
            }
            ForEach(ReviewMarkupColor.Meaning.allCases, id: \.self) { meaning in
                Button(meaning.title, systemImage: hit.color == meaning.ink.rawValue ? "checkmark" : meaning.glyph) {
                    selected = hit.id
                    recolor(hit.id, meaning.ink)
                }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { delete(hit.id) }
        } else {
            // The spot is read when the item is chosen, in the picture as it is then.
            Button("Add Comment Here", systemImage: "mappin.and.ellipse") { place({ .newPin($0) }, at: spot) }
                .disabled(here == nil || saving)
            Button("Add Text Label Here", systemImage: "textformat") { place({ .newLabel($0) }, at: spot) }
                .disabled(here == nil || saving)
        }
    }

    private func place(_ make: (CGPoint) -> TextEntry, at spot: ReviewPointerSpot) {
        guard let at = spot.normalized else { return }
        selected = nil
        entryText = ""
        entry = make(at)
    }

    /// The pins as they will read in the comment the agent gets.
    private var pinList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Pins, sent with your comment")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(document.pins.enumerated()), id: \.element.id) { number, pin in
                Button {
                    selected = pin.id
                    tool = .pin
                    beginEdit(pin.id)
                } label: {
                    Text("\(number + 1). \((pin.text ?? "").isEmpty ? "(no note)" : pin.text ?? "")")
                        .font(.footnote)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pin \(number + 1): \(pin.text ?? "")")
                .accessibilityHint("Edit this pin's note")
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("reviewPinList")
    }

    // MARK: Editing

    private var entryTitle: String {
        switch entry {
        case .newLabel: "Add Text"
        case .newPin: "Add Pin"
        case .edit(let id): marks.first { $0.id == id }?.kind == .pin ? "Edit Pin" : "Edit Text"
        case nil: ""
        }
    }

    private var entryPrompt: String {
        switch entry {
        case .newPin: "What is here?"
        case .edit(let id) where marks.first { $0.id == id }?.kind == .pin: "What is here?"
        default: "Text on image"
        }
    }

    private var entryButton: String {
        if case .edit = entry { return "Done" }
        return entry == nil ? "Done" : "Place"
    }

    private func beginEdit(_ id: UUID) {
        guard let item = marks.first(where: { $0.id == id }) else { return }
        entryText = item.text ?? ""
        entry = .edit(id)
    }

    private func confirmEntry() {
        let text = String(entryText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ReviewMarkupItem.textLimit))
        defer { entry = nil; entryText = "" }
        switch entry {
        case .newLabel(let spot):
            guard !text.isEmpty else { return }
            let item = ReviewMarkupItem(kind: .text, color: color.rawValue, weight: weight.rawValue,
                                        points: [point(spot)], text: text)
            record { marks.append(item) }
            selected = item.id
        case .newPin(let spot):
            // A pin may be dropped first and described later; it reads "(no note)" until then.
            let item = ReviewMarkupItem(kind: .pin, color: color.rawValue, points: [point(spot)], text: text)
            record { marks.append(item) }
            selected = item.id
        case .edit(let id):
            guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
            if marks[index].kind == .text, text.isEmpty { return }
            record { marks[index].text = text }
        case nil: break
        }
    }

    private func point(_ spot: CGPoint) -> ReviewMarkupPoint { ReviewMarkupPoint(x: spot.x, y: spot.y) }

    private func setColor(_ ink: ReviewMarkupColor) {
        inkName = ink.rawValue
        if let id = selected, let index = marks.firstIndex(where: { $0.id == id }), marks[index].color != ink.rawValue {
            record { marks[index].color = ink.rawValue }
        }
    }

    /// Colour of one mark only; the ink used for new marks is left alone.
    private func recolor(_ id: UUID, _ ink: ReviewMarkupColor) {
        guard let index = marks.firstIndex(where: { $0.id == id }), marks[index].color != ink.rawValue else { return }
        record { marks[index].color = ink.rawValue }
    }

    private func reweight(_ id: UUID, _ value: ReviewMarkupWeight) {
        guard let index = marks.firstIndex(where: { $0.id == id }), marks[index].weight != value.rawValue else { return }
        record { marks[index].weight = value.rawValue }
    }

    private func resize(_ id: UUID, by factor: Double) {
        guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
        let size = marks[index].size * factor
        record {
            marks[index].size = min(ReviewMarkupItem.sizeRange.upperBound, max(ReviewMarkupItem.sizeRange.lowerBound, size))
        }
    }

    private func delete(_ id: UUID) {
        record { marks.removeAll { $0.id == id } }
        selected = nil
    }

    /// A change made in one step (a button, a finished stroke): the marks before it can be undone.
    private func record(_ change: () -> Void) {
        undoStack.append(marks)
        redoStack.removeAll()
        change()
        markupID = UUID()
    }

    private func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(marks)
        marks = previous
        afterHistory()
    }

    private func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(marks)
        marks = next
        afterHistory()
    }

    private func afterHistory() {
        draft = nil
        if let selected, !marks.contains(where: { $0.id == selected }) { self.selected = nil }
        markupID = UUID()
    }

    private func select(_ choice: ReviewMarkupTool) {
        draft = nil
        tool = choice
    }

    // MARK: Drawing

    private func pixels(_ spot: CGPoint) -> CGPoint {
        CGPoint(x: spot.x * imageSize.width, y: spot.y * imageSize.height)
    }

    private var touchRadius: Double { min(imageSize.width, imageSize.height) * 0.012 }

    /// How far from a mark a tap still counts as on it, on screen: generous for a finger.
    private var selectionTolerance: CGFloat {
        #if os(iOS)
        22
        #else
        8
        #endif
    }

    /// The same reach in pixels of the image, whatever the zoom.
    private var selectionRadius: Double { Double(selectionTolerance / viewScale) }

    private func topItem(at spot: CGPoint) -> ReviewMarkupItem? {
        ReviewMarkupGeometry.topmost(in: marks, at: pixels(spot), radius: selectionRadius, in: imageSize)
    }

    /// The end or size handle of the selected mark under `spot`, if any.
    private func handle(at spot: CGPoint) -> (id: UUID, end: Int)? {
        guard let item = selectedItem else { return nil }
        let reach = max(ReviewMarkupGeometry.handleRadius(in: imageSize) * 1.6, selectionRadius)
        let target = pixels(spot)
        let handles = ReviewMarkupGeometry.handles(item, in: imageSize)
        let hit = handles.enumerated()
            .map { ($0.offset, hypot(target.x - $0.element.x, target.y - $0.element.y)) }
            .filter { $0.1 <= reach }
            .min { $0.1 < $1.1 }
        return hit.map { (item.id, $0.0) }
    }

    private func draw(from start: CGPoint, to end: CGPoint, ended: Bool) {
        guard !saving, picture != nil else { return }
        if gesture == nil { beginGesture(at: start) }
        defer { if ended { finishGesture() } }
        guard let active = gesture else { return }
        switch active {
        case .erase(let last):
            erase(from: last, to: end)
            gesture = .erase(last: end)
            eraserAt = ended ? nil : end
        case .move(let id, let original, let startedSelected):
            guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
            marks[index] = original.translated(dx: end.x - start.x, dy: end.y - start.y)
            if ended, startedSelected, hypot(end.x - start.x, end.y - start.y) < 0.004,
               original.kind == .text || original.kind == .pin { beginEdit(id) }
        case .reshape(let id, let handleEnd):
            guard let index = marks.firstIndex(where: { $0.id == id }), marks[index].points.indices.contains(handleEnd) else { return }
            marks[index].points[handleEnd] = point(CGPoint(x: max(0, min(1, end.x)), y: max(0, min(1, end.y))))
        case .pending(let hit):
            // Little movement: a tap. It selects the mark under it, or lets go of the selection.
            // More: the drag was meant for the tool, so it draws.
            let moved = hypot((end.x - start.x) * imageSize.width, (end.y - start.y) * imageSize.height) * Double(viewScale)
            let drawsHere = tool.kind != nil && tool != .text && tool != .pin
            if moved > 6, drawsHere {
                selected = nil
                gesture = .draw
                draw(from: start, to: end, ended: ended)
                return
            }
            if ended, moved <= 6 { selected = hit }
        case .resize(let id):
            guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
            marks[index].size = ReviewMarkupGeometry.size(forHandleAt: pixels(end), of: marks[index], in: imageSize)
        case .create:
            if ended, hypot(end.x - start.x, end.y - start.y) < 0.01 {
                entryText = ""
                entry = tool == .pin ? .newPin(end) : .newLabel(end)
            }
        case .draw:
            guard let kind = tool.kind else { return }
            if kind == .stroke {
                var points = [point(start)]
                if let draft { points = draft.points }
                if points.last != point(end) { points.append(point(end)) }
                if ended {
                    draft = nil
                    let smoothed = ReviewMarkupSmoothing.smoothed(points)
                    record { marks.append(ReviewMarkupItem(kind: .stroke, color: color.rawValue, weight: weight.rawValue,
                                                           points: smoothed)) }
                } else {
                    draft = ReviewMarkupItem(kind: .stroke, color: color.rawValue, weight: weight.rawValue, points: points)
                }
            } else {
                let item = ReviewMarkupItem(kind: kind, color: color.rawValue, weight: weight.rawValue,
                                            points: [point(start), point(end)])
                if ended {
                    draft = nil
                    if hypot(end.x - start.x, end.y - start.y) > 0.003 { record { marks.append(item) } }
                } else {
                    draft = item
                }
            }
        }
    }

    private func beginGesture(at start: CGPoint) {
        gestureSnapshot = marks
        switch tool {
        case .hand:
            gesture = nil
        case .eraser:
            selected = nil
            gesture = .erase(last: start)
            eraserAt = start
            erase(from: start, to: start)
        case .text, .pin:
            let kind: ReviewMarkupItem.Kind = tool == .pin ? .pin : .text
            if let grabbed = handle(at: start) {
                gesture = selectedItem?.kind == .text ? .resize(grabbed.id) : .reshape(grabbed.id, end: grabbed.end)
            } else if let hit = topItem(at: start) {
                let wasSelected = selected == hit.id
                selected = hit.id
                if wasSelected || hit.kind == kind {
                    gesture = .move(hit.id, original: hit, startedSelected: wasSelected)
                } else {
                    gesture = .pending(hit.id)
                }
            } else {
                selected = nil
                gesture = .create
            }
        default:
            if let grabbed = handle(at: start) {
                gesture = selectedItem?.kind == .text ? .resize(grabbed.id) : .reshape(grabbed.id, end: grabbed.end)
            } else if let hit = topItem(at: start) {
                if selected == hit.id {
                    gesture = .move(hit.id, original: hit, startedSelected: true)
                } else {
                    gesture = .pending(hit.id)
                }
            } else if selected != nil {
                gesture = .pending(nil)
            } else {
                gesture = .draw
            }
        }
    }

    /// Whole items under the eraser go, along the path it travelled.
    private func erase(from: CGPoint, to: CGPoint) {
        let steps = max(1, Int((hypot((to.x - from.x) * imageSize.width, (to.y - from.y) * imageSize.height)
                                / max(1, touchRadius)).rounded(.up)))
        let reach = Double(eraserReach) * min(imageSize.width, imageSize.height)
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            let spot = pixels(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            marks.removeAll { ReviewMarkupGeometry.hits($0, at: spot, radius: reach, in: imageSize) }
        }
    }

    /// One drag, one undo step: whatever it moved, resized or erased.
    private func finishGesture() {
        if let before = gestureSnapshot, before != marks {
            undoStack.append(before)
            redoStack.removeAll()
            markupID = UUID()
        }
        if let selected, !marks.contains(where: { $0.id == selected }) { self.selected = nil }
        gestureSnapshot = nil
        gesture = nil
        eraserAt = nil
    }

    /// A second finger landed (or the system took the touch): the stroke, shape or erase in progress
    /// never happened, so a two-finger tap leaves no stray dot behind.
    private func cancelGesture() {
        draft = nil
        if let before = gestureSnapshot { marks = before }
        finishGesture()
    }

    /// Two-finger tap undoes, three-finger tap redoes: the toolbar's stacks, in every tool.
    private func multiTap(_ tap: ReviewTouchTap) {
        switch tap {
        case .undo:
            guard !undoStack.isEmpty else { return }
            undo()
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        case .redo:
            redo()
        }
    }

    private func send() async {
        guard canSend else {
            if embedded, !saving { failure = "Draw on the picture or write a note first." }
            return
        }
        saving = true
        failure = nil
        defer { saving = false }
        let markup: ReviewMarkupAttachment?
        if !marks.isEmpty, let picture {
            guard let png = ReviewMarkupPicture.png(image: picture.bitmap, items: marks) else {
                failure = "Couldn’t render the drawing."
                return
            }
            markup = ReviewMarkupAttachment(id: markupID, png: png)
        } else {
            markup = nil
        }
        let sent: Bool
        if let item {
            // In a request with several things to answer this chooses the answer; the shared
            // Send Answer button writes it.
            // A comment typed in the file's field and not sent rides along, as with every decision.
            let combined = ReviewDraftNotes.combine(document.comment(note: note),
                                                    ReviewDraftNotes.shared.text(request: request, item: item))
            sent = await model.submitDecision(request, item: item, status: .changesRequested, comment: combined, markup: markup)
            if sent { ReviewDraftNotes.shared.clear(request: request, id: item.id) }
        } else if let question {
            sent = await model.comment(request, question: question, text: document.comment(note: note), markup: markup)
        } else {
            return
        }
        guard sent else {
            failure = model.errorMessage ?? "Couldn’t send the review feedback."
            return
        }
        // Embedded, the enlarged view closes itself in `didSend`.
        if !embedded { dismiss() }
        didSend()
    }
}

private extension View {
    /// A keyboard shortcut that is left off while it would clash with typing.
    @ViewBuilder
    func shortcut(_ key: KeyEquivalent, modifiers: EventModifiers, enabled: Bool) -> some View {
        if enabled { keyboardShortcut(key, modifiers: modifiers) } else { self }
    }
}

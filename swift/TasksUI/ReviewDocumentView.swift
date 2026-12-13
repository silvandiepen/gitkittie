import GitKanbanKit
import GitKittieKit
import SwiftUI

/// A text file in a review (an agent's plan, notes, a README), read in place: Markdown drawn,
/// other text monospaced. Point at a section (hover on the Mac, tap on the iPhone) to remark on
/// it or rewrite it. Rewrites show as a diff (taken out struck through in red, put in on
/// green); remarks sit under their section. Nothing is written until Send, which sends every
/// remark and the edited file at once (ReviewDocument, AppModel.sendDocumentReview);
/// "Send & Ask Changes" also decides Changes through `submitDecision`.
/// Once edits are sent, the page shows them as a diff against the original.
struct ReviewDocumentView: View {
    @Environment(AppModel.self) private var model
    let request: ReviewRequest
    let item: ReviewItem

    @State private var original: String?
    @State private var failed = false
    /// The edited copy attached to the latest edits comment, once loaded.
    @State private var sentCopy: String?
    @State private var showsSentEdits = true
    /// Rewritten sections not sent yet, by section index.
    @State private var edits: [Int: String] = [:]
    /// Remarks not sent yet, by section index.
    @State private var remarks: [Int: [String]] = [:]
    @State private var focused: Int?
    @State private var editing: Int?
    @State private var editText = ""
    @State private var remarking: Int?
    @State private var remarkText = ""
    @State private var sending = false

    private var readOnly: Bool { model.isReadOnly(request) }
    private var isMarkdown: Bool { ReviewDocument.isMarkdown(item.file) }
    private var fileName: String { (item.file as NSString).lastPathComponent }
    private var latestEdits: ReviewComment? { item.comments.last { ReviewDocument.isEditedCopy($0.image) } }
    private var draftCount: (edits: Int, remarks: Int) { (edits.count, remarks.values.reduce(0) { $0 + $1.count }) }
    private var hasDrafts: Bool { draftCount.edits + draftCount.remarks > 0 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let original {
                    header
                    if showsSentEdits, let sentCopy, !hasDrafts {
                        sentEditsPage(original: original, edited: sentCopy)
                    } else {
                        let sections = ReviewDocument.sections(original)
                        let sent = sentRemarks(in: sections)
                        ForEach(Array(sections.enumerated()), id: \.offset) { index, section in
                            sectionRow(index, section.text, sent: sent[index] ?? [])
                        }
                        if let loose = sent[nil], !loose.isEmpty {
                            Divider().padding(.vertical, 6)
                            ForEach(Array(loose.enumerated()), id: \.offset) { _, remark in
                                RemarkBubble(by: remark.by, text: remark.text, quote: remark.quote)
                            }
                        }
                    }
                } else if failed {
                    Label("Can't read \(fileName)", systemImage: "doc.badge.exclamationmark").foregroundStyle(.secondary)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding(20)
            #if os(macOS)
            // The Mac's file card puts the status badge in the top-left corner.
            .padding(.top, 22)
            #endif
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if hasDrafts { sendBar } }
        .task(id: item.id) { await load() }
        .task(id: latestEdits?.image) { await loadSentCopy() }
        .accessibilityIdentifier("reviewDocument")
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text").foregroundStyle(.secondary)
            Text(fileName).font(.headline)
            Spacer()
            if sentCopy != nil, !hasDrafts {
                Toggle("Show Sent Edits", isOn: $showsSentEdits)
                    .toggleStyle(.button).controlSize(.small)
                    .help("Show the edits you sent as changes to the original, or the original with its remarks")
            } else if !readOnly, !hasDrafts {
                Text(hintText).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 4)
    }

    private var hintText: String {
        #if os(macOS)
        "Point at a passage to remark on it or edit it."
        #else
        "Tap a passage to remark on it or edit it."
        #endif
    }

    @ViewBuilder
    private func sectionRow(_ index: Int, _ text: String, sent: [SentRemark]) -> some View {
        let isActive = focused == index || editing == index || remarking == index
        VStack(alignment: .leading, spacing: 8) {
            if editing == index {
                TextEditor(text: $editText)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: max(90, CGFloat(editText.split(separator: "\n", omittingEmptySubsequences: false).count) * 20 + 24))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.accent, lineWidth: 1))
                    .accessibilityIdentifier("reviewDocumentEditor")
                HStack {
                    if edits[index] != nil {
                        Button("Undo Edit", role: .destructive) { edits[index] = nil; editing = nil }
                    }
                    Spacer()
                    Button("Cancel") { editing = nil }
                    Button("Done") { finishEdit(index, original: text) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                }
                .controlSize(.small)
            } else if let edited = edits[index] {
                ReviewTextDiff(old: text, new: edited)
            } else {
                rendered(text)
            }
            ForEach(Array(sent.enumerated()), id: \.offset) { _, remark in
                RemarkBubble(by: remark.by, text: remark.text)
            }
            ForEach(Array((remarks[index] ?? []).enumerated()), id: \.offset) { position, remark in
                RemarkBubble(by: nil, text: remark) { remarks[index]?.remove(at: position); if remarks[index]?.isEmpty == true { remarks[index] = nil } }
            }
            if remarking == index {
                TextField("Your remark on this passage", text: $remarkText, axis: .vertical)
                    .lineLimit(2...8)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addRemark(index) }
                    .accessibilityIdentifier("reviewDocumentRemarkField")
                HStack {
                    Spacer()
                    Button("Cancel") { remarking = nil; remarkText = "" }
                    Button("Add Remark") { addRemark(index) }
                        .buttonStyle(.borderedProminent)
                        .disabled(remarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isActive ? Theme.accent.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            if edits[index] != nil || !(remarks[index] ?? []).isEmpty || !sent.isEmpty {
                Capsule().fill(edits[index] != nil ? Color.green : Color.yellow).frame(width: 3).padding(.vertical, 4)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !readOnly, focused == index, editing != index, remarking != index { actions(index, text) }
        }
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { inside in
            if inside { focused = index } else if focused == index { focused = nil }
        }
        #else
        .onTapGesture { if editing == nil { focused = focused == index ? nil : index } }
        #endif
        .contextMenu {
            if !readOnly {
                Button("Remark…", systemImage: "text.bubble") { startRemark(index) }
                Button("Edit Text", systemImage: "pencil") { startEdit(index, text) }
            }
        }
    }

    private func actions(_ index: Int, _ text: String) -> some View {
        HStack(spacing: 4) {
            Button { startRemark(index) } label: { Label("Remark", systemImage: "text.bubble") }
                .accessibilityIdentifier("reviewDocumentRemark")
            Button { startEdit(index, text) } label: { Label("Edit", systemImage: "pencil") }
                .accessibilityIdentifier("reviewDocumentEdit")
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .offset(y: -10)
    }

    @ViewBuilder
    private func rendered(_ text: String) -> some View {
        if isMarkdown {
            MarkdownPage(markdown: text)
        } else {
            Text(text).font(.system(.callout, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sentEditsPage(original: String, edited: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let comment = latestEdits {
                Label("Edits sent by \(comment.by)", systemImage: "pencil.and.list.clipboard")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let sections = ReviewDocument.sections(original)
            let sent = sentRemarks(in: sections)
            // Remarks by the original text of their section, to show them under it here too.
            let byText = Dictionary(sent.compactMap { key, value in key.map { (sections[$0].text, value) } }, uniquingKeysWith: +)
            ForEach(Array(ReviewDocument.diff(old: original, new: edited).enumerated()), id: \.offset) { _, change in
                VStack(alignment: .leading, spacing: 8) {
                    switch change {
                    case .same(let text): rendered(text)
                    case .removed(let text): ReviewTextDiff(old: text, new: nil)
                    case .added(let text): ReviewTextDiff(old: nil, new: text)
                    case .changed(let old, let new): ReviewTextDiff(old: old, new: new)
                    }
                    ForEach(Array((byText[change.originalText ?? ""] ?? []).enumerated()), id: \.offset) { _, remark in
                        RemarkBubble(by: remark.by, text: remark.text)
                    }
                }
                .padding(.horizontal, 10)
            }
        }
    }

    private var sendBar: some View {
        HStack(spacing: 10) {
            let count = draftCount
            Text([count.edits > 0 ? "\(count.edits) edit\(count.edits == 1 ? "" : "s")" : nil,
                  count.remarks > 0 ? "\(count.remarks) remark\(count.remarks == 1 ? "" : "s")" : nil]
                .compactMap { $0 }.joined(separator: " · ") + " not sent")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("Discard", role: .destructive) { edits = [:]; remarks = [:]; editing = nil; remarking = nil }
                .disabled(sending)
            Button("Send") { send(askChanges: false) }
                .disabled(sending)
                .accessibilityIdentifier("reviewDocumentSend")
            Button("Send & Ask Changes") { send(askChanges: true) }
                .buttonStyle(.borderedProminent)
                .disabled(sending)
                .accessibilityIdentifier("reviewDocumentSendChanges")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Actions

    private func startEdit(_ index: Int, _ text: String) {
        remarking = nil
        editText = edits[index] ?? text
        editing = index
    }

    private func finishEdit(_ index: Int, original text: String) {
        let trimmed = editText.trimmingCharacters(in: .newlines)
        edits[index] = trimmed == text ? nil : trimmed
        editing = nil
    }

    private func startRemark(_ index: Int) {
        editing = nil
        remarkText = ""
        remarking = index
    }

    private func addRemark(_ index: Int) {
        let text = remarkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        remarks[index, default: []].append(text)
        remarkText = ""
        remarking = nil
    }

    private func send(askChanges: Bool) {
        guard let original else { return }
        let sections = ReviewDocument.sections(original)
        let remarkList = remarks.sorted { $0.key < $1.key }.flatMap { index, list in
            list.map { (quote: sections.indices.contains(index) ? sections[index].text : "", remark: $0) }
        }
        let edited = edits.isEmpty ? nil : ReviewDocument.applying(edits, to: original)
        sending = true
        Task {
            defer { sending = false }
            guard await model.sendDocumentReview(request, item: item, original: original, remarks: remarkList, edited: edited) else { return }
            edits = [:]
            remarks = [:]
            showsSentEdits = true
            if askChanges {
                // The request as just rewritten, so the decision lands on top of the comments.
                let current = model.reviewRequest(request.ref) ?? request
                let fresh = current.items.first { $0.id == item.id } ?? item
                let what = [edited != nil ? "suggested edits" : nil, remarkList.isEmpty ? nil : "remarks"].compactMap { $0 }.joined(separator: " and ")
                await model.submitDecision(current, item: fresh, status: .changesRequested, comment: "See my \(what) on \(fileName).")
            }
        }
    }

    private func load() async {
        guard let data = await model.assetData(request, file: item.file) else { failed = true; return }
        // Review documents are small; a very large file is cut rather than frozen on.
        original = String(decoding: data.prefix(400_000), as: UTF8.self)
    }

    private func loadSentCopy() async {
        guard let file = latestEdits?.image, let data = await model.assetData(request, file: file) else { sentCopy = nil; return }
        sentCopy = String(decoding: data.prefix(400_000), as: UTF8.self)
    }

    // MARK: Sent remarks

    private struct SentRemark { let by: String; let text: String; let quote: String? }

    /// The remarks already in the review, by the section they quote (nil: no section matches).
    private func sentRemarks(in sections: [ReviewDocument.Section]) -> [Int?: [SentRemark]] {
        var result: [Int?: [SentRemark]] = [:]
        for comment in item.comments {
            guard let remark = ReviewDocument.remark(in: comment.text) else { continue }
            let index = ReviewDocument.section(for: remark.quote, in: sections)
            result[index, default: []].append(SentRemark(by: comment.by, text: remark.remark, quote: index == nil ? remark.quote : nil))
        }
        return result
    }
}

/// A remark under its passage: sent ones with who wrote them, drafts with a remove button.
private struct RemarkBubble: View {
    let by: String?
    let text: String
    var quote: String? = nil
    var remove: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: by == nil ? "text.bubble" : "text.bubble.fill").foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 2) {
                if let quote { Text(quote).font(.caption).italic().foregroundStyle(.secondary).lineLimit(2) }
                Text(text).font(.callout).textSelection(.enabled)
                Text(by.map { "by \($0)" } ?? "Not sent yet").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let remove {
                Button(action: remove) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Remove this remark")
            }
        }
        .padding(8)
        .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// A section's change: words taken out struck through in red, words put in on green. A
/// removed section is struck through whole, an added one green whole.
struct ReviewTextDiff: View {
    let old: String?
    let new: String?

    var body: some View {
        Text(attributed)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel(accessibility)
    }

    private var attributed: AttributedString {
        switch (old, new) {
        case let (old?, new?):
            let parts = ReviewDocument.wordDiff(old: old, new: new)
            return parts.enumerated().reduce(into: AttributedString()) { result, entry in
                switch entry.element {
                case .same(let text): result += AttributedString(text)
                case .removed(let text):
                    result += Self.removed(text)
                    // Taken-out words straight before put-in ones get a space, so they don't run together.
                    if case .added? = parts.dropFirst(entry.offset + 1).first, text.last?.isWhitespace == false {
                        result += AttributedString(" ")
                    }
                case .added(let text): result += Self.added(text)
                }
            }
        case let (old?, nil): return Self.removed(old)
        case let (nil, new?): return Self.added(new)
        default: return AttributedString()
        }
    }

    private var accessibility: String {
        switch (old, new) {
        case let (old?, new?): "Changed from: \(old). To: \(new)"
        case let (old?, nil): "Removed: \(old)"
        case let (nil, new?): "Added: \(new)"
        default: ""
        }
    }

    static func removed(_ text: String) -> AttributedString {
        var part = AttributedString(text)
        part.strikethroughStyle = .single
        part.foregroundColor = .red
        part.backgroundColor = Color.red.opacity(0.12)
        return part
    }

    static func added(_ text: String) -> AttributedString {
        var part = AttributedString(text)
        part.backgroundColor = Color.green.opacity(0.28)
        return part
    }
}

private extension ReviewDocument.Change {
    /// The section's text in the original, when it was there.
    var originalText: String? {
        switch self {
        case .same(let text), .removed(let text): text
        case .changed(let old, _): old
        case .added: nil
        }
    }
}

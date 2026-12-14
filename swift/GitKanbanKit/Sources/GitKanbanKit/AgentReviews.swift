import Foundation
import GitKittieKit

/// Agent polling often repeats the same review listing in quick succession. Keep parsed
/// requests briefly so a warm list call does not refetch every review.md over the provider API.
private actor AgentReviewReadCache {
    static let shared = AgentReviewReadCache()
    private struct Entry { let at: Date; let requests: [ReviewRequest] }
    private var entries: [String: Entry] = [:]

    func requests(key: String, load: @Sendable () async -> [ReviewRequest]) async -> [ReviewRequest] {
        if let entry = entries[key], Date().timeIntervalSince(entry.at) < 3 { return entry.requests }
        let value = await load()
        entries[key] = Entry(at: Date(), requests: value)
        return value
    }

    func invalidate(key: String) { entries[key] = nil }
}

// Review requests, for an agent: ask for a review, read the decisions, record that they
// were acted on, and clear a finished request away. The files are the same ones the
// review screens read and write (`<board>/review/<request>/review.md` and its assets).

extension AgentBoard {
    private func path(_ parts: String...) -> String { parts.filter { !$0.isEmpty }.joined(separator: "/") }

    /// The folder this board's review requests live in.
    func reviewFolder() async throws -> String {
        let config = try await shell().config
        guard let folder = Review.reviewFolder(config.reviewPath, projectFolder: folder) else {
            throw AgentBoardError("This board has no place for review requests.")
        }
        return folder
    }

    private func requests() async throws -> [ReviewRequest] {
        let folder = try await reviewFolder()
        guard let reviewCacheKey else {
            return await RemoteBoardStore.loadReviews(source: source, folder: folder)
        }
        return await AgentReviewReadCache.shared.requests(key: "\(reviewCacheKey)|\(folder)") {
            await RemoteBoardStore.loadReviews(source: source, folder: folder)
        }
    }

    private func request(_ id: String) async throws -> ReviewRequest {
        let all = try await requests()
        let key = id.lowercased()
        if let found = all.first(where: { $0.id.lowercased() == key || ($0.folder.split(separator: "/").last.map { $0.lowercased() } == key) }) {
            return found
        }
        throw AgentBoardError("No review request \"\(id)\" on this board. The requests are: \(all.map(\.id).joined(separator: ", ")).")
    }

    /// Apply a review mutation to the latest file version. Hosted sources use compare-and-swap;
    /// when another device changes the request, reread it and replay the semantic edit.
    private func updateReviewFile(path: String, message: String, transform: (String) throws -> String) async throws -> String {
        if let versioned = source as? any VersionedBoardSource {
            for attempt in 0..<3 {
                let (text, version) = try await versioned.readVersioned(path)
                let updated = try transform(text)
                do {
                    try await versioned.write(path: path, text: updated, ifVersion: version, message: message)
                    return updated
                } catch is SourceConflictError where attempt < 2 {
                    continue
                } catch is SourceConflictError {
                    throw AgentBoardError("The review kept changing while these updates were being saved. Retry the review operation.")
                }
            }
        } else {
            let text = try await source.readText(path)
            let updated = try transform(text)
            try await source.write(path: path, text: updated, message: message)
            return updated
        }
        throw AgentBoardError("The review kept changing while these updates were being saved. Retry the review operation.")
    }

    private func handledText(_ text: String, request: ReviewRequest, itemID: String, shippedTo: String? = nil) throws -> String {
        let current = Review.parse(text, folder: request.folder)
        if let item = current.items.first(where: { $0.id == itemID }) {
            guard item.status != .pending else {
                throw AgentBoardError("\(itemID) has no decision yet, so there is nothing to handle. Wait for the reviewer.")
            }
            return try Review.markHandled(text, itemID: itemID, shippedTo: shippedTo, at: now())
        } else if let question = current.questions.first(where: { $0.id == itemID }) {
            guard question.isAnswered else {
                throw AgentBoardError("Question \(itemID) has no answer yet, so there is nothing to handle. Wait for the reviewer.")
            }
            return try Review.markQuestionHandled(text, questionID: itemID, at: now())
        } else if let check = current.checks.first(where: { $0.id == itemID }) {
            guard check.status != .pending else {
                throw AgentBoardError("Check \(itemID) has no decision yet, so there is nothing to handle. Wait for the reviewer.")
            }
            return try Review.markCheckHandled(text, checkID: itemID, at: now())
        } else if itemID == Self.requestCommentsID {
            // The reviewer's comments on the request as a whole.
            guard !current.comments.isEmpty else {
                throw AgentBoardError("\(current.id) has no comments on the request itself, so there is nothing to handle.")
            }
            return try Review.markRequestCommentsHandled(text, at: now())
        }
        let ids = current.items.map(\.id) + current.questions.map(\.id) + current.checks.map(\.id)
        throw AgentBoardError("No item, question or check \"\(itemID)\" in \(current.id). They are: \(ids.joined(separator: ", ")).")
    }

    static func describe(_ item: ReviewItem) -> [String: Any] {
        var out: [String: Any] = ["id": item.id, "file": item.file, "kind": item.kind.rawValue, "status": item.status.rawValue,
                                  "to_handle": item.awaitingAgent]
        out["note"] = item.note
        out["before"] = item.before
        out["group"] = item.group
        out["revises"] = item.revises
        out["decided_by"] = item.decidedBy
        out["decided_at"] = item.decidedAt
        out["handled_at"] = item.handledAt
        out["shipped_to"] = item.shippedTo
        if !item.comments.isEmpty { out["comments"] = comments(item.comments) }
        describe(item.actions, into: &out)
        return out
    }

    /// `on_accept` / `on_changes` / `on_reject`, each a list of `{move, to, comment, assign}`; only the ones set.
    static func describe(_ actions: ReviewActions, into out: inout [String: Any]) {
        for outcome in ReviewOutcome.allCases where !actions[outcome].isEmpty {
            out[outcome.key] = actions[outcome].map { action -> [String: Any] in
                var entry: [String: Any] = ["to": action.to, "comment": action.comment]
                entry["move"] = action.move
                entry["assign"] = action.assign
                return entry
            }
        }
    }

    static func describe(_ check: ReviewCheck) -> [String: Any] {
        var out: [String: Any] = [
            "id": check.id, "url": check.url, "status": check.status.rawValue, "to_handle": check.awaitingAgent,
            "sizes": check.sizes.map { size -> [String: Any] in
                var entry: [String: Any] = ["id": size.id, "label": size.label, "ua": size.ua.rawValue]
                entry["viewport"] = size.viewport
                return entry
            },
            "checklist": check.checklist.map { ["id": $0.id, "text": $0.text] },
            "result_keys": check.resultKeys,
            "results": check.results.mapValues { result -> [String: Any] in
                var entry: [String: Any] = ["answers": result.answers.mapValues { answer -> [String: Any] in
                    var a: [String: Any] = ["result": answer.result.rawValue]
                    a["note"] = answer.note
                    a["at"] = answer.at
                    return a
                }]
                entry["viewport"] = result.viewport
                entry["by"] = result.by
                entry["at"] = result.at
                entry["screenshot"] = result.screenshot
                return entry
            },
            "failed": check.failures.map { failure -> [String: Any] in
                var entry: [String: Any] = ["size": failure.size, "item": failure.item, "text": failure.text, "result": failure.result.rawValue]
                entry["note"] = failure.note
                entry["screenshot"] = failure.screenshot
                return entry
            },
        ]
        if !check.appearance.isEmpty { out["appearance"] = check.appearance.map(\.rawValue) }
        out["title"] = check.title
        out["note"] = check.note
        out["revises"] = check.revises
        out["decided_by"] = check.decidedBy
        out["decided_at"] = check.decidedAt
        out["handled_at"] = check.handledAt
        if check.isLocalOnly { out["reachable"] = "only on the machine that serves it" }
        if !check.comments.isEmpty { out["comments"] = comments(check.comments) }
        describe(check.actions, into: &out)
        return out
    }

    static func describe(_ run: ActionRun) -> [String: Any] {
        var out: [String: Any] = ["on": run.on.rawValue, "card": run.card, "to": run.to, "result": run.result.rawValue,
                                  "by": run.by, "at": run.at]
        out["entry"] = run.entry
        out["from"] = run.from
        out["reason"] = run.reason
        out["undone_at"] = run.undoneAt
        return out
    }

    /// What `review handle` takes for the request's own comments.
    public static let requestCommentsID = "comments"

    static func comments(_ comments: [ReviewComment]) -> [[String: Any]] {
        comments.map { comment -> [String: Any] in
            var entry: [String: Any] = ["by": comment.by, "at": comment.at, "text": comment.text]
            // A marked-up copy of the file, in the request's folder.
            entry["image"] = comment.image
            // A drawing on a video at one moment: the time, the note and every mark's position,
            // and (`frame`) the frame at that time with the marks drawn on it.
            if let reading = ReviewVideoAnnotation.parse(comment.text) {
                var annotation: [String: Any] = ["time_seconds": reading.time, "time": reading.timeLabel,
                                                 "note": reading.note, "marks": reading.marks]
                annotation["frame"] = comment.image
                entry["video_annotation"] = annotation
            }
            return entry
        }
    }

    static func describe(_ question: ReviewQuestion) -> [String: Any] {
        var out: [String: Any] = [
            "id": question.id, "question": question.question, "select": question.select.rawValue,
            "other": question.allowsOther, "status": question.isAnswered ? "answered" : "pending",
            "to_handle": question.awaitingAgent,
            "options": question.options.map { option -> [String: Any] in
                var entry: [String: Any] = ["id": option.id, "label": option.label]
                entry["detail"] = option.detail
                entry["image"] = option.image
                entry["image_alt"] = option.imageAlt
                return entry
            },
        ]
        out["detail"] = question.detail
        out["image"] = question.image
        out["image_alt"] = question.imageAlt
        if question.isAnswered {
            out["answer"] = question.answer
            out["answer_labels"] = question.chosen.map(\.label)
        }
        out["answer_other"] = question.answerOther
        out["answered_by"] = question.answeredBy
        out["answered_at"] = question.answeredAt
        out["handled_at"] = question.handledAt
        if !question.comments.isEmpty { out["comments"] = comments(question.comments) }
        return out
    }

    static func describe(_ request: ReviewRequest, items: [ReviewItem]? = nil, questions: [ReviewQuestion]? = nil,
                         checks: [ReviewCheck]? = nil) -> [String: Any] {
        let summary = request.summary
        var out: [String: Any] = [
            "request": request.id, "title": request.title, "folder": request.folder,
            "pending": summary.pending, "to_handle": summary.awaitingAgent,
            "items": (items ?? request.items).map(describe),
            "for": request.assignedTo,
            "outcome": request.outcome?.rawValue ?? NSNull(),
        ]
        let questions = questions ?? request.questions
        if !questions.isEmpty { out["questions"] = questions.map(describe) }
        let checks = checks ?? request.checks
        if !checks.isEmpty { out["checks"] = checks.map(describe) }
        if !request.actionsRun.isEmpty { out["actions_run"] = request.actionsRun.map(describe) }
        // The reviewer's word on the request as a whole; `comments_to_handle` until
        // `review handle <request> comments`.
        if !request.comments.isEmpty {
            out["comments"] = comments(request.comments)
            out["comments_to_handle"] = !request.unhandledComments.isEmpty
            out["comments_handled_at"] = request.commentsHandledAt
        }
        describe(request.actions, into: &out)
        out["due"] = request.due
        out["card"] = request.card
        out["question"] = request.question
        out["requested_by"] = request.requestedBy
        out["requested_at"] = request.requestedAt
        out["notify"] = request.notify.rawValue
        return out
    }

    /// The board's review requests. `state`: `to_handle` (decided or answered by the
    /// reviewer, not yet acted on: only those items and questions are listed), `pending`
    /// (still waiting for the reviewer), or `all`.
    public func listReviews(state: String?, card: String?, forUser: String? = nil) async throws -> [[String: Any]] {
        let wanted = (state ?? "to_handle").lowercased()
        guard ["to_handle", "pending", "all"].contains(wanted) else {
            throw AgentBoardError("\"state\" is to_handle, pending or all.")
        }
        var all = try await requests()
        if let card { all = all.filter { $0.card?.lowercased() == card.lowercased() } }
        if let forUser { all = all.filter { $0.isFor(forUser) } }
        return all.compactMap { request -> [String: Any]? in
            switch wanted {
            case "to_handle":
                let items = request.items.filter(\.awaitingAgent)
                let questions = request.questions.filter(\.awaitingAgent)
                let checks = request.checks.filter(\.awaitingAgent)
                return items.isEmpty && questions.isEmpty && checks.isEmpty && request.unhandledComments.isEmpty ? nil
                    : Self.describe(request, items: items, questions: questions, checks: checks)
            case "pending":
                return request.summary.pending > 0 ? Self.describe(request) : nil
            default:
                return Self.describe(request)
            }
        }
    }

    /// A file handed over with a review item.
    public struct ReviewUpload {
        public var item: Review.NewItem
        public var data: Data
        public var preview: Data?
        public var before: Data?
        public init(item: Review.NewItem, data: Data, preview: Data? = nil, before: Data? = nil) {
            self.item = item
            self.data = data
            self.preview = preview
            self.before = before
        }
    }

    /// A picture written into the request's folder for a question or an option to show.
    public struct ReviewImageFile {
        public var file: String
        public var data: Data
        public init(file: String, data: Data) { self.file = file; self.data = data }
    }

    static func safeFileName(_ raw: String) throws -> String {
        guard raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.contains("/"), !raw.contains("\\"), !raw.contains(":"), raw != ".", raw != "..",
              raw.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }) else {
            throw AgentBoardError("\"\(raw)\" must be a plain file name inside the review request folder.")
        }
        let name = raw
        guard !name.trimmingCharacters(in: CharacterSet(charactersIn: ".-")).isEmpty, !name.hasPrefix("."), name.lowercased() != Review.fileName else {
            throw AgentBoardError("\"\(raw)\" cannot be a file name here.")
        }
        return name
    }

    /// Check the questions an agent asks before anything is written: ids that are free in
    /// the request, a question text, options with ids and labels, and something to answer
    /// with (an option, or room for an own answer).
    static func validate(_ questions: [Review.NewQuestion], taken: inout Set<String>) throws {
        for question in questions {
            guard !question.id.isEmpty, taken.insert(question.id.lowercased()).inserted else {
                throw AgentBoardError("Question id \"\(question.id)\" is empty or already used in this request. Give every item and question its own id.")
            }
            guard !question.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentBoardError("Question \"\(question.id)\" needs its \"question\" text.")
            }
            guard !question.options.isEmpty || question.allowsOther else {
                throw AgentBoardError("Question \"\(question.id)\" needs options, or \"other\": true for a free answer.")
            }
            var optionIDs = Set<String>()
            for option in question.options {
                guard !option.id.isEmpty, optionIDs.insert(option.id).inserted else {
                    throw AgentBoardError("Option id \"\(option.id)\" of question \"\(question.id)\" is empty or used twice.")
                }
                guard !option.label.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw AgentBoardError("Option \"\(option.id)\" of question \"\(question.id)\" needs a label.")
                }
            }
        }
    }

    /// Ask for a review: write the files and the request. With the id of an existing
    /// request the items and questions are added to it (a new round), which is how a redo
    /// is submitted. A request holds files to judge, questions to answer, or both.
    public func createReview(request existing: String?, card: String?, title: String?, question: String?, notes: String?,
                             uploads: [ReviewUpload], questions: [Review.NewQuestion] = [], checks: [Review.NewCheck] = [],
                             images: [ReviewImageFile] = [],
                             notify: ReviewNotify? = nil, options: Review.RequestOptions? = nil,
                             agent: String) async throws -> [String: Any] {
        guard !uploads.isEmpty || !questions.isEmpty || !checks.isEmpty || (existing != nil && (notify != nil || options != nil)) else {
            throw AgentBoardError("A review request needs at least one item, question or browser check.")
        }
        let shell = try await shell()
        let root = try await reviewFolder()
        let all = await RemoteBoardStore.loadReviews(source: source, folder: root)

        var current: ReviewRequest?
        let id: String
        if let existing {
            let found = try await request(existing)
            current = found
            id = found.id
        } else {
            guard let title, !title.trimmingCharacters(in: .whitespaces).isEmpty else { throw AgentBoardError("A new review request needs a title.") }
            let base = [card, Self.slug(title)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "-")
            var candidate = base.isEmpty ? "review" : base
            var n = 2
            while all.contains(where: { $0.id.lowercased() == candidate.lowercased() || $0.folder.hasSuffix("/" + candidate) }) {
                candidate = "\(base)-\(n)"; n += 1
            }
            id = candidate
        }
        if let card {
            // A request points at a card of this board: catch a typo before anything is written.
            _ = try await find(card, in: shell)
        }
        let requestFolder = current?.folder ?? path(root, id)
        let requestCard = card ?? current?.card

        if let current {
            let existingText = try await source.readText(current.path)
            try Review.validateForWrite(existingText, folder: current.folder)
        }

        var taken = Set(((current?.items.map(\.id) ?? []) + (current?.questions.map(\.id) ?? []) + (current?.checks.map(\.id) ?? [])).map { $0.lowercased() })
        try Self.validate(questions, taken: &taken)
        var warnings: [String] = []
        for check in checks {
            try Self.validate(check, taken: &taken, existing: current?.checks ?? [])
            if check.isLocalOnly { warnings.append("\(check.id): \(check.url) only opens on the machine that serves it; give a preview or tailnet address so the reviewer's phone can open it.") }
            try await validate(check.actions, entry: check.id, requestCard: requestCard, shell: shell)
        }
        for upload in uploads {
            try await validate(upload.item.actions, entry: upload.item.id, requestCard: requestCard, shell: shell)
        }
        if let options {
            try Self.validate(options.assignedTo, users: shell.config.users)
            if let due = options.due, due.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) == nil {
                throw AgentBoardError("\"due\" is a day: YYYY-MM-DD.")
            }
            try await validate(options.actions, entry: nil, requestCard: requestCard, shell: shell)
            let hasDecisions = !uploads.isEmpty || !checks.isEmpty || !(current?.items.isEmpty ?? true) || !(current?.checks.isEmpty ?? true)
            if !options.actions.isEmpty, !hasDecisions {
                throw AgentBoardError("A request with only questions never has an outcome, so its on_accept / on_changes / on_reject would never run. Add files or browser checks, or leave the actions out.")
            }
        }
        var items: [Review.NewItem] = []
        var files: [(String, Data)] = []
        for upload in uploads {
            var item = upload.item
            guard !item.id.isEmpty, taken.insert(item.id.lowercased()).inserted else {
                throw AgentBoardError("Item id \"\(item.id)\" is empty or already used in this request. Give every item and question its own id.")
            }
            guard !upload.data.isEmpty else { throw AgentBoardError("The file of item \"\(item.id)\" is empty.") }
            if let revises = item.revises, current?.items.contains(where: { $0.id == revises }) != true {
                throw AgentBoardError("Item \"\(item.id)\" revises \"\(revises)\", which is not an item of this request.")
            }
            if let kind = item.kind, ReviewKind(rawValue: kind) == nil {
                throw AgentBoardError("kind \"\(kind)\" is not one of: \(ReviewKind.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            item.file = try Self.safeFileName(item.file)
            files.append((item.file, upload.data))
            if let preview = upload.preview, let name = item.preview {
                item.preview = try Self.safeFileName(name)
                files.append((item.preview!, preview))
            } else {
                item.preview = nil
            }
            if let name = item.before {
                let name = try Self.safeFileName(name)
                let rasterExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic"]
                guard name.lowercased() != item.file.lowercased(),
                      (item.kind == nil || item.kind == ReviewKind.image.rawValue),
                      [name, item.file].allSatisfy({ rasterExtensions.contains(($0 as NSString).pathExtension.lowercased()) })
                else { throw AgentBoardError("A comparison needs two distinct PNG, JPEG, WebP or HEIC image files.") }
                if let before = upload.before {
                    guard !before.isEmpty else { throw AgentBoardError("The before image of \(item.id) is empty.") }
                    files.append((name, before))
                }
                item.before = name
            }
            items.append(item)
        }
        // Pictures of questions and options: new ones are written next to the files; a name
        // that was not handed over must already be a file of this request's folder (or one
        // of its items' files in this call).
        var imageFiles: [(String, Data)] = []
        for image in images {
            guard !image.data.isEmpty else { throw AgentBoardError("The picture \"\(image.file)\" is empty.") }
            imageFiles.append((try Self.safeFileName(image.file), image.data))
        }
        var known = Set((files + imageFiles).map(\.0))
        for item in items {
            guard let before = item.before, !known.contains(before) else { continue }
            guard current != nil, (try? await source.readData(path(requestFolder, before))) != nil else {
                throw AgentBoardError("The before image \(before) is missing. Upload it with before_file_name and before_base64.")
            }
        }
        var questions = questions
        for q in questions.indices {
            if let name = questions[q].image {
                questions[q].image = try await Self.referencedImage(name, known: &known, folder: current == nil ? nil : requestFolder, source: source, what: "question \"\(questions[q].id)\"")
            }
            for o in questions[q].options.indices {
                guard let name = questions[q].options[o].image else { continue }
                questions[q].options[o].image = try await Self.referencedImage(name, known: &known, folder: current == nil ? nil : requestFolder, source: source, what: "option \"\(questions[q].options[o].id)\" of question \"\(questions[q].id)\"")
            }
        }
        files += imageFiles
        var text: String
        if let current {
            text = try Review.appendItems(try await source.readText(current.path), items, questions: questions, checks: checks)
            if let notify { text = try Review.setNotify(text, notify) }
            if let options { text = try Review.setOptions(text, options) }
        } else {
            text = try Review.render(id: id, project: shell.project.name, card: card, title: title ?? id, question: question,
                                     requestedBy: agent, at: now(), notes: notes, items: items, questions: questions,
                                     checks: checks, notify: notify, options: options ?? Review.RequestOptions())
        }
        try Review.validateForWrite(text, folder: requestFolder)
        let message = current == nil ? "chore(tasks): request review \(id)" : "chore(tasks): add a round to review \(id)"
        let filePaths = files.map(\.0)
        guard Set(filePaths).count == filePaths.count, !filePaths.contains(Review.fileName) else {
            throw AgentBoardError("Review files need distinct names, and none can be named \(Review.fileName).")
        }
        var changes = Dictionary(uniqueKeysWithValues: files.map { (path(requestFolder, $0.0), $0.1) })
        changes[path(requestFolder, Review.fileName)] = Data(text.utf8)
        let batched = try await (source as? any BatchWritable)?.writeFiles(changes, message: message) ?? false
        if !batched {
            for (name, data) in files {
                try await source.writeData(path: path(requestFolder, name), data: data, message: "chore(tasks): add \(name) to review \(id)")
            }
            try await source.write(path: path(requestFolder, Review.fileName), text: text, message: message)
        }
        await AgentReviewReadCache.shared.invalidate(key: "\(reviewCacheKey ?? "")|\(root)")
        var out: [String: Any] = ["request": id, "folder": requestFolder, "items": items.map(\.id)]
        if !questions.isEmpty { out["questions"] = questions.map(\.id) }
        if !checks.isEmpty { out["checks"] = checks.map(\.id) }
        if let notify { out["notify"] = notify.rawValue }
        if let options, !options.assignedTo.isEmpty { out["for"] = options.assignedTo }
        if !warnings.isEmpty { out["warnings"] = warnings }
        return out
    }

    /// The name of a picture a question or option shows: a plain file name that is handed over
    /// in this call or already in the request's folder.
    private static func referencedImage(_ raw: String, known: inout Set<String>, folder: String?, source: any BoardWritable,
                                        what: String) async throws -> String {
        let name = try safeFileName(raw)
        if known.contains(name) { return name }
        if let folder, (try? await source.readData(folder + "/" + name)) != nil {
            known.insert(name)
            return name
        }
        throw AgentBoardError("The picture \"\(name)\" of \(what) is not in the request. Give it as \"image_file_name\" with \"image_base64\", or name a file already in the request's folder.")
    }

    /// Check a browser check before anything is written: a free id, a web address, a
    /// checklist with distinct ids, known sizes, and `revises` naming a check of this request.
    static func validate(_ check: Review.NewCheck, taken: inout Set<String>, existing: [ReviewCheck]) throws {
        guard !check.id.isEmpty, taken.insert(check.id.lowercased()).inserted else {
            throw AgentBoardError("Check id \"\(check.id)\" is empty or already used in this request. Give every item, question and check its own id.")
        }
        guard let url = URL(string: check.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw AgentBoardError("Check \"\(check.id)\": \"url\" must be an http or https address.")
        }
        guard !check.checklist.isEmpty else {
            throw AgentBoardError("Check \"\(check.id)\" needs a checklist: the statements to answer pass or fail at each size.")
        }
        var lineIDs = Set<String>()
        for line in check.checklist {
            guard !line.text.trimmingCharacters(in: .whitespaces).isEmpty, !line.id.isEmpty, lineIDs.insert(line.id).inserted else {
                throw AgentBoardError("Check \"\(check.id)\": every checklist line needs text and its own id (\"\(line.id)\" is empty or used twice).")
            }
        }
        var sizeIDs = Set<String>()
        for size in check.sizes {
            guard sizeIDs.insert(size.id).inserted else { throw AgentBoardError("Check \"\(check.id)\": size \"\(size.id)\" is listed twice.") }
            guard size.width != nil || size.id == CheckSize.defaultID else {
                throw AgentBoardError("Check \"\(check.id)\": size \"\(size.id)\" is not a preset (\(CheckSize.presets.map(\.id).joined(separator: ", "))) and has no width and height.")
            }
        }
        if let revises = check.revises, !existing.contains(where: { $0.id == revises }) {
            throw AgentBoardError("Check \"\(check.id)\" revises \"\(revises)\", which is not a check of this request.")
        }
    }

    /// `for` names users of the board.
    static func validate(_ assigned: [String], users: [User]) throws {
        for id in assigned where !users.contains(where: { $0.id.lowercased() == id.lowercased() }) {
            throw AgentBoardError("\"for\": \(id) is not a user of this board. The users are: \(users.map(\.id).joined(separator: ", ")).")
        }
    }

    /// A file of a request (a screenshot from a browser check, an annotated image, an asset),
    /// for an agent without a clone of the board. `path` is relative to the request's folder.
    public func reviewFile(request id: String, path relative: String, maxBytes: Int = 15_000_000) async throws -> [String: Any] {
        let found = try await request(id)
        guard let full = Review.joinRelative(found.folder, relative), full.hasPrefix(found.folder + "/") else {
            throw AgentBoardError("\"\(relative)\" is not a file inside \(found.id).")
        }
        let data: Data
        do { data = try await source.readData(full) } catch {
            throw AgentBoardError("\(found.id) has no file \"\(relative)\".")
        }
        guard data.count <= maxBytes else {
            throw AgentBoardError("\"\(relative)\" is \(data.count) bytes, more than \(maxBytes); read it from the board's repository instead (\(full)).")
        }
        return ["request": found.id, "path": relative, "bytes": data.count, "content_base64": data.base64EncodedString()]
    }

    /// Record that a decided item or an answered question was acted on. When that leaves
    /// nothing pending and nothing to handle, the request is finished and (unless `keep`)
    /// cleared away. An answered question is fixed from then on.
    public func handleReviewItem(request id: String, item itemID: String, shippedTo: String?, keep: Bool) async throws -> [String: Any] {
        let found = try await request(id)
        let text = try await updateReviewFile(path: found.path, message: "chore(tasks): handle \(itemID) of review \(found.id)") {
            try handledText($0, request: found, itemID: itemID, shippedTo: shippedTo)
        }
        await AgentReviewReadCache.shared.invalidate(key: "\(reviewCacheKey ?? "")|\(try await reviewFolder())")
        let fresh = Review.parse(text, folder: found.folder)
        let summary = fresh.summary
        var out: [String: Any] = ["request": fresh.id, "item": itemID, "pending": summary.pending, "to_handle": summary.awaitingAgent]
        if summary.pending == 0, summary.awaitingAgent == 0 {
            if keep {
                out["finished"] = true
            } else {
                out["closed"] = try await remove(fresh)
            }
        }
        return out
    }

    /// Record several decided items or answered questions in one review-file write. The
    /// complete request is validated before any mutation, so a bad id cannot leave a
    /// partially handled batch behind.
    public func handleReviewItems(request id: String, items itemIDs: [String], keep: Bool) async throws -> [String: Any] {
        guard !itemIDs.isEmpty else { throw AgentBoardError("Give at least one item to handle.") }
        guard Set(itemIDs).count == itemIDs.count else { throw AgentBoardError("An item may appear only once in a batch.") }
        let found = try await request(id)
        let transform: (String) throws -> String = { original in
            try itemIDs.reduce(original) { text, itemID in
                try handledText(text, request: found, itemID: itemID)
            }
        }
        if !keep {
            let latestText = try await source.readText(found.path)
            let candidate = Review.parse(try transform(latestText), folder: found.folder)
            let summary = candidate.summary
            if summary.pending == 0, summary.awaitingAgent == 0 {
                return ["request": candidate.id, "items": itemIDs, "pending": 0, "to_handle": 0,
                        "closed": try await remove(candidate)]
            }
        }
        let text = try await updateReviewFile(path: found.path, message: "chore(tasks): handle \(itemIDs.count) items of review \(found.id)", transform: transform)
        let fresh = Review.parse(text, folder: found.folder)
        let summary = fresh.summary
        var out: [String: Any] = ["request": fresh.id, "items": itemIDs, "pending": summary.pending, "to_handle": summary.awaitingAgent]
        if summary.pending == 0, summary.awaitingAgent == 0 {
            if keep {
                out["finished"] = true
            } else {
                out["closed"] = try await remove(fresh)
            }
        }
        return out
    }

    /// Clear a finished request away: its folder and files. Refused while the reviewer
    /// still has items to decide or the agent has decisions to act on, unless `force`.
    public func closeReview(request id: String, force: Bool) async throws -> [String: Any] {
        let found = try await request(id)
        let summary = found.summary
        if !force, summary.pending > 0 || summary.awaitingAgent > 0 {
            let open = found.items.filter { $0.status == .pending }.map(\.id) + found.questions.filter { !$0.isAnswered }.map(\.id)
                + found.checks.filter { $0.status == .pending }.map(\.id)
            let unhandled = found.items.filter(\.awaitingAgent).map(\.id) + found.questions.filter(\.awaitingAgent).map(\.id)
                + found.checks.filter(\.awaitingAgent).map(\.id)
            throw AgentBoardError("\(found.id) is not finished. Waiting for the reviewer: \(open.isEmpty ? "none" : open.joined(separator: ", ")). Decided or answered but not handled: \(unhandled.isEmpty ? "none" : unhandled.joined(separator: ", ")). Handle those first, or pass force.")
        }
        let removed = try await remove(found)
        await AgentReviewReadCache.shared.invalidate(key: "\(reviewCacheKey ?? "")|\(try await reviewFolder())")
        return ["request": found.id, "closed": removed]
    }

    /// Delete a request's files (those directly in its folder, and one level below).
    private func remove(_ request: ReviewRequest) async throws -> Int {
        var files: [String] = []
        for entry in try await source.list(request.folder) {
            if entry.kind == .directory {
                files += ((try? await source.list(entry.path)) ?? []).filter { $0.kind == .file }.map(\.path)
            } else {
                files.append(entry.path)
            }
        }
        // The request file goes last: until then the request still shows, with what is left.
        let ordered = files.filter { !$0.hasSuffix("/" + Review.fileName) } + files.filter { $0.hasSuffix("/" + Review.fileName) }
        if try await (source as? any BatchWritable)?.deleteFiles(ordered, message: "chore(tasks): close review \(request.id)") ?? false {
            return ordered.count
        }
        for file in ordered {
            try await source.delete(path: file, message: "chore(tasks): close review \(request.id)")
        }
        return ordered.count
    }

    /// Wait until the reviewer has decided or answered something that is not handled yet, and return
    /// it; an empty list when `timeout` passes first. Looks every `interval` seconds.
    public func waitForReviews(card: String?, timeout: TimeInterval, interval: TimeInterval = 15) async throws -> [[String: Any]] {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let found = try await listReviews(state: "to_handle", card: card)
            if !found.isEmpty || Date() >= deadline { return found }
            try await Task.sleep(nanoseconds: UInt64(max(1, min(interval, deadline.timeIntervalSinceNow)) * 1_000_000_000))
        }
    }
}

import Foundation
import GitKittieKit

// Answers chosen in a request with more than one thing to answer, held until the reviewer
// sends them. Choosing writes nothing: the choice shows on its item as "chosen, not sent",
// can be changed or cleared, and one shared Send Answer button writes everything chosen in a
// single review write (one commit, one run of the review's actions). A request with a single
// thing to answer keeps answering at once.

/// A decision on one file, chosen and not sent.
public struct HeldDecision: Equatable, Sendable {
    public var status: ReviewStatus
    public var comment: String?
    /// A drawing on the picture, saved when the answer is sent.
    public var markup: ReviewMarkupAttachment?
    /// Drawings on a video at moments of it, saved when the answer is sent.
    public var videoAnnotations: [ReviewVideoAnnotationAttachment]
    /// Picking one option of a group: approves it and rejects the group's other options.
    public var pick: Bool

    public init(status: ReviewStatus, comment: String? = nil, markup: ReviewMarkupAttachment? = nil,
                videoAnnotations: [ReviewVideoAnnotationAttachment] = [], pick: Bool = false) {
        self.status = status
        self.comment = comment
        self.markup = markup
        self.videoAnnotations = videoAnnotations
        self.pick = pick
    }

    /// A drawing goes with it, which explains a change without a written comment.
    var hasDrawing: Bool { markup != nil || !videoAnnotations.isEmpty }
}

/// An answer to one question, chosen and not sent.
public struct HeldQuestionAnswer: Equatable, Sendable {
    public var choices: [String]
    public var other: String?
    public var comment: String?

    public init(choices: [String], other: String?, comment: String?) {
        self.choices = choices
        self.other = other
        self.comment = comment
    }
}

/// Everything chosen and not sent in one request.
public struct HeldReviewAnswers: Equatable, Sendable {
    public var decisions: [String: HeldDecision] = [:]
    public var answers: [String: HeldQuestionAnswer] = [:]

    public init() {}

    public var isEmpty: Bool { decisions.isEmpty && answers.isEmpty }
}

/// Where one entry of a request stands for the reviewer: still waiting, answered but the answer
/// not sent yet, or answered (with the decision, a question counting as approved).
public enum ReviewMarkState: Equatable, Sendable {
    case waiting
    case held
    case decided(ReviewStatus)
}

public extension ReviewRequest {
    /// More than one thing to answer: answers are chosen first and sent together.
    var holdsAnswers: Bool { items.count + questions.count > 1 }

    /// The answers that still belong to this request (an item or question may be gone since).
    func heldCount(_ held: HeldReviewAnswers) -> Int {
        let itemIDs = Set(items.map(\.id))
        let questionIDs = Set(questions.map(\.id))
        return held.decisions.keys.filter(itemIDs.contains).count + held.answers.keys.filter(questionIDs.contains).count
    }

    /// Where `entry` stands with `held` taken into account. A chosen answer is `.held` however it
    /// compares with what is written; taking a file back to waiting leaves it `.waiting`.
    func markState(of entry: ReviewEntry, applying held: HeldReviewAnswers) -> ReviewMarkState {
        switch entry {
        case .question(let question):
            if held.answers[question.id] != nil { return .held }
            return question.isAnswered ? .decided(.approved) : .waiting
        case .check(let check):
            return check.status == .pending ? .waiting : .decided(check.status)
        case .item(let item):
            let shown = held.isEmpty ? item.status : (statuses(applying: held)[item.id] ?? item.status)
            if shown == .pending { return .waiting }
            if held.decisions[item.id] != nil || shown != item.status { return .held }
            return .decided(shown)
        }
    }

    /// The next entry that still needs an answer (one with an answer chosen and not sent no
    /// longer does), after the one with `id`, wrapping round.
    func nextWaiting(after id: String?, in entries: [ReviewEntry], applying held: HeldReviewAnswers) -> ReviewEntry? {
        let waiting = Set(entries.filter { markState(of: $0, applying: held) == .waiting }.map(\.id))
        guard let id, let index = entries.firstIndex(where: { $0.id == id }) else { return entries.first { waiting.contains($0.id) } }
        return entries[(index + 1)...].first { waiting.contains($0.id) } ?? entries[..<index].first { waiting.contains($0.id) }
    }

    /// How many entries wait and have an answer chosen but not sent: they stop waiting once sent.
    func heldWaitingCount(_ held: HeldReviewAnswers) -> Int {
        guard !held.isEmpty else { return 0 }
        return entries.filter { $0.isWaiting && markState(of: $0, applying: held) == .held }.count
    }

    /// What still waits for the reviewer's answer: the entries without a decision, less those
    /// with an answer chosen and not sent.
    func waitingCount(applying held: HeldReviewAnswers) -> Int {
        max(0, summary.pending - heldWaitingCount(held))
    }

    /// The decision each file would have once `held` is sent: its own chosen decision, or
    /// rejected when another option of its group is picked, else the one it has.
    func statuses(applying held: HeldReviewAnswers) -> [String: ReviewStatus] {
        var result: [String: ReviewStatus] = [:]
        let pickedGroups = Dictionary(grouping: items.filter { held.decisions[$0.id]?.pick == true && $0.group != nil },
                                      by: { $0.group ?? "" })
        for item in items {
            if let decision = held.decisions[item.id] {
                result[item.id] = decision.pick ? .approved : decision.status
            } else if let group = item.group, pickedGroups[group] != nil, item.status != .rejected {
                result[item.id] = .rejected
            } else {
                result[item.id] = item.status
            }
        }
        return result
    }

    /// Why `held` can't be sent as it is, or `nil`: the rules each answer has on its own
    /// (Changes needs a comment) and the pick-one rule over all of them together.
    func problem(sending held: HeldReviewAnswers) -> String? {
        for item in items {
            guard let decision = held.decisions[item.id] else { continue }
            if !decision.hasDrawing, !ReviewDecisionRule.canSend(decision.status, comment: decision.comment) {
                return ReviewDecisionRule.commentRequired
            }
        }
        let result = statuses(applying: held)
        for group in groups where group.pickOne {
            let approved = group.items.filter { result[$0.id] == .approved }
            let touched = approved.contains { held.decisions[$0.id] != nil }
            if approved.count > 1, touched {
                return PickOneConflict(group: group.name ?? "", items: approved.map(\.id)).message
            }
        }
        return nil
    }

    /// The edits that send `held`, all in one list: a decision per file (and its comment or
    /// marked-up image, `markupFiles` by item id, and its video annotations, `videoFiles` by item
    /// id in the order of the decision's annotations), picking one option rejecting the group's
    /// others, and an answer (and its comment) per question. Items and questions come in file
    /// order; whatever the request no longer has is left out.
    func edits(sending held: HeldReviewAnswers, markupFiles: [String: String] = [:], videoFiles: [String: [String]] = [:],
               by: String, at: Date) -> [ReviewEdit] {
        var edits: [ReviewEdit] = []
        for item in items {
            guard let decision = held.decisions[item.id] else { continue }
            if decision.pick {
                defer {
                    if let note = decision.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                        edits.append(.comment(item: item.id, by: by, text: note, image: nil, at: at))
                    }
                }
                if let group = item.group {
                    if item.status != .approved { edits.append(.decision(item: item.id, status: .approved, by: by, at: at)) }
                    let others = items.filter {
                        $0.group == group && $0.id != item.id && $0.status != .rejected && held.decisions[$0.id] == nil
                    }
                    edits += others.map { .decision(item: $0.id, status: .rejected, by: by, at: at) }
                } else {
                    edits.append(.decision(item: item.id, status: .approved, by: by, at: at))
                }
                continue
            }
            let note = (decision.comment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            edits.append(.decision(item: item.id, status: decision.status, by: by, at: at))
            if let file = markupFiles[item.id] {
                edits.append(.comment(item: item.id, by: by, text: note.isEmpty ? "See the marked-up image." : note, image: file, at: at))
            } else if !note.isEmpty {
                edits.append(.comment(item: item.id, by: by, text: note, image: nil, at: at))
            }
            if let files = videoFiles[item.id] {
                edits += AppModel.videoAnnotationEdits(item: item.id, decision.videoAnnotations, files: files, by: by, at: at)
            }
        }
        for question in questions {
            guard let answer = held.answers[question.id] else { continue }
            edits.append(.answer(question: question.id, choices: answer.choices, other: answer.other, by: by, at: at))
            let note = (answer.comment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { edits.append(.questionComment(question: question.id, by: by, text: note, at: at)) }
        }
        return edits
    }
}

extension AppModel {
    /// What is chosen and not sent in a request.
    public func held(_ request: ReviewRequest) -> HeldReviewAnswers { heldReviewAnswers[request.ref] ?? HeldReviewAnswers() }

    /// How many answers wait to be sent.
    public func heldCount(_ request: ReviewRequest) -> Int { request.heldCount(held(request)) }

    /// Where an entry stands for the reviewer, counting what is chosen and not sent.
    public func markState(_ request: ReviewRequest, _ entry: ReviewEntry) -> ReviewMarkState {
        request.markState(of: entry, applying: held(request))
    }

    /// The next entry that still needs an answer, counting what is chosen and not sent.
    public func nextWaiting(_ request: ReviewRequest, after id: String?, in entries: [ReviewEntry]) -> ReviewEntry? {
        request.nextWaiting(after: id, in: entries, applying: held(request))
    }

    /// How many waiting entries have an answer chosen and not sent.
    public func heldWaitingCount(_ request: ReviewRequest) -> Int { request.heldWaitingCount(held(request)) }

    /// What still waits, less what is answered and not sent.
    public func waitingCount(_ request: ReviewRequest) -> Int { request.waitingCount(applying: held(request)) }

    /// A file's decision as the reviewer sees it: the chosen one when there is one.
    public func shownStatus(_ request: ReviewRequest, _ item: ReviewItem) -> ReviewStatus {
        guard let held = heldReviewAnswers[request.ref], !held.isEmpty else { return item.status }
        return request.statuses(applying: held)[item.id] ?? item.status
    }

    /// Whether the file's decision is chosen and not sent (itself, or by picking another option).
    public func isHeld(_ request: ReviewRequest, _ item: ReviewItem) -> Bool {
        guard let held = heldReviewAnswers[request.ref], !held.isEmpty else { return false }
        if held.decisions[item.id] != nil { return true }
        return request.statuses(applying: held)[item.id] != item.status
    }

    /// Decide on a file: written at once in a request with one thing to answer, otherwise
    /// chosen and held until `sendHeldAnswers`. The rules of `decide` hold either way.
    /// Returns whether it was written or chosen.
    @discardableResult
    public func submitDecision(_ request: ReviewRequest, item: ReviewItem, status: ReviewStatus,
                               comment: String? = nil, markup: ReviewMarkupAttachment? = nil,
                               videoAnnotations: [ReviewVideoAnnotationAttachment] = []) async -> Bool {
        guard request.holdsAnswers else {
            return await decide(request, item: item, status: status, comment: comment, markup: markup,
                                videoAnnotations: videoAnnotations)
        }
        guard markup != nil || !videoAnnotations.isEmpty || ReviewDecisionRule.canSend(status, comment: comment) else {
            errorMessage = ReviewDecisionRule.commentRequired
            return false
        }
        guard !isReadOnly(request) else {
            errorMessage = readOnlyNotice(request)
            return false
        }
        guard markup == nil || item.kind == .image else {
            errorMessage = "Markup can only be attached to a review image."
            return false
        }
        guard videoAnnotations.isEmpty || item.kind == .video else {
            errorMessage = ReviewVideoAnnotationAttachment.videoOnly
            return false
        }
        errorMessage = nil
        let note = comment.map(Self.trimmed) ?? ""
        var held = self.held(request)
        if status == item.status, note.isEmpty, markup == nil, videoAnnotations.isEmpty {
            // Choosing what it already is leaves nothing to send.
            held.decisions[item.id] = nil
        } else {
            held.decisions[item.id] = HeldDecision(status: status, comment: note.isEmpty ? nil : note, markup: markup,
                                                   videoAnnotations: videoAnnotations)
        }
        store(held, for: request)
        return true
    }

    /// Choose one option of a pick-one group: approves it and rejects the group's others
    /// when sent. Written at once in a request with one thing to answer.
    @discardableResult
    public func submitPick(_ request: ReviewRequest, item: ReviewItem, comment: String? = nil) async -> Bool {
        guard request.holdsAnswers else { return await pick(request, item: item, comment: comment) }
        guard !isReadOnly(request) else {
            errorMessage = readOnlyNotice(request)
            return false
        }
        errorMessage = nil
        var held = self.held(request)
        if let group = item.group {
            // One pick per group: the earlier one is replaced.
            for other in request.items where other.group == group && other.id != item.id && held.decisions[other.id]?.pick == true {
                held.decisions[other.id] = nil
            }
        }
        let note = comment.map(Self.trimmed) ?? ""
        if note.isEmpty, held.decisions[item.id]?.pick == true || (item.status == .approved && !request.hasUnrejectedOthers(of: item)) {
            held.decisions[item.id] = nil
        } else {
            held.decisions[item.id] = HeldDecision(status: .approved, comment: note.isEmpty ? nil : note, pick: true)
        }
        store(held, for: request)
        return true
    }

    /// Answer a question: written at once in a request with one thing to answer, otherwise
    /// chosen and held until `sendHeldAnswers`. Returns whether it was written or chosen.
    @discardableResult
    public func submitAnswer(_ request: ReviewRequest, question: ReviewQuestion, choices: [String],
                             other: String?, comment: String?) async -> Bool {
        guard request.holdsAnswers else {
            return await answer(request, question: question, choices: choices, other: other, comment: comment)
        }
        guard !isReadOnly(request) else {
            errorMessage = readOnlyNotice(request)
            return false
        }
        errorMessage = nil
        var held = self.held(request)
        let note = comment.map(Self.trimmed) ?? ""
        held.answers[question.id] = HeldQuestionAnswer(choices: choices, other: other, comment: note.isEmpty ? nil : note)
        store(held, for: request)
        return true
    }

    /// Take back a chosen decision.
    public func clearHeld(_ request: ReviewRequest, itemID: String) {
        var held = self.held(request)
        held.decisions[itemID] = nil
        store(held, for: request)
    }

    /// Take back a chosen answer.
    public func clearHeld(_ request: ReviewRequest, questionID: String) {
        var held = self.held(request)
        held.answers[questionID] = nil
        store(held, for: request)
    }

    /// Take back everything chosen.
    public func clearHeld(_ request: ReviewRequest) {
        heldReviewAnswers[request.ref] = nil
    }

    private func store(_ held: HeldReviewAnswers, for request: ReviewRequest) {
        heldReviewAnswers[request.ref] = held.isEmpty ? nil : held
    }

    /// Send everything chosen in a request in one review write: one commit, one run of the
    /// request's actions. The rules of each answer are checked now, against the request as
    /// it is. When it fails the error is in `errorMessage` and everything stays chosen.
    /// Returns whether it was written (or nothing was chosen).
    @discardableResult
    public func sendHeldAnswers(_ request: ReviewRequest) async -> Bool {
        let ref = request.ref
        guard let held = heldReviewAnswers[ref], !held.isEmpty else { return true }
        let request = reviewRequest(ref) ?? request
        errorMessage = nil
        guard !isReadOnly(request) else {
            errorMessage = readOnlyNotice(request)
            return false
        }
        guard reviewSource(for: request) != nil else {
            errorMessage = "The review source is unavailable."
            return false
        }
        if let problem = request.problem(sending: held) {
            errorMessage = problem
            return false
        }
        let by = reviewerID(for: request)
        let at = ReviewEdit.now()
        var files: [String: String] = [:]
        for item in request.items {
            guard let markup = held.decisions[item.id]?.markup else { continue }
            guard let file = await writeReviewAnnotation(request, subjectID: item.id, image: markup.png,
                                                         fileExtension: "png", id: markup.id) else { return false }
            files[item.id] = file
        }
        var videoFiles: [String: [String]] = [:]
        for item in request.items {
            guard let annotations = held.decisions[item.id]?.videoAnnotations, !annotations.isEmpty else { continue }
            guard let written = await writeVideoAnnotations(request, item: item, annotations) else { return false }
            videoFiles[item.id] = written
        }
        let edits = request.edits(sending: held, markupFiles: files, videoFiles: videoFiles, by: by, at: at)
        guard !edits.isEmpty else {
            heldReviewAnswers[ref] = nil
            return true
        }
        await rewriteReview(request, edits)
        guard errorMessage == nil else { return false }
        heldReviewAnswers[ref] = nil
        forgetVideoAnnotations(request, itemIDs: videoFiles.keys)
        return true
    }
}

private extension ReviewRequest {
    /// Whether the item's group has other options not rejected yet (what picking would reject).
    func hasUnrejectedOthers(of item: ReviewItem) -> Bool {
        guard let group = item.group else { return false }
        return items.contains { $0.group == group && $0.id != item.id && $0.status != .rejected }
    }
}

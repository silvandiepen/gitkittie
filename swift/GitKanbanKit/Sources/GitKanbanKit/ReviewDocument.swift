import Foundation
import GitKittieKit

/// Reviewing a text file (an agent's plan, notes, a README): the file as sections the reviewer
/// can remark on or rewrite, the changes as a diff, and how both reach the agent.
///
/// What is written to the review, so an agent reads it without the app:
/// - a remark is an ordinary comment that quotes the passage first (`> …`, then the remark);
/// - edits are one comment whose attachment (`image`, as for a marked-up picture) is the whole
///   edited file under `annotations/`, with the changes as a ```diff block in its text.
public enum ReviewDocument {
    /// Files reviewed as text rather than opened in another app.
    public static func isText(_ file: String) -> Bool {
        ["md", "markdown", "txt", "text", "json", "yaml", "yml", "csv", "log", "swift", "ts", "js", "html", "htm", "css", "xml"]
            .contains((file as NSString).pathExtension.lowercased())
    }

    /// Files shown as a rendered web page (with a View Source toggle), not as source text.
    /// An item stays kind `other`: the extension decides, so an agent that sends `kind: other`
    /// (or `html`-less) still gets a page.
    public static func isWebPage(_ file: String) -> Bool {
        ["html", "htm"].contains((file as NSString).pathExtension.lowercased())
    }

    public static func isMarkdown(_ file: String) -> Bool {
        ["md", "markdown"].contains((file as NSString).pathExtension.lowercased())
    }

    /// A file of an edited copy (a comment's attachment): text, not a picture.
    public static func isEditedCopy(_ attachment: String?) -> Bool {
        guard let attachment else { return false }
        return isText(attachment)
    }

    // MARK: Sections

    /// One part of the file a remark or an edit is about: a paragraph, a heading, a list, a
    /// code block. `range` is where it sits in the original text, so an edit replaces exactly
    /// it and everything else keeps its spacing.
    public struct Section: Equatable, Sendable {
        public var text: String
        public var range: Range<String.Index>
    }

    /// The text cut at blank lines; a heading is a section of its own, a fenced code block is
    /// never cut.
    public static func sections(_ text: String) -> [Section] {
        var sections: [Section] = []
        var start: String.Index?
        var end = text.startIndex
        var inFence = false
        func close() {
            if let s = start { sections.append(Section(text: String(text[s..<end]), range: s..<end)) }
            start = nil
        }
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[lineStart..<lineEnd]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isFence = trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
            if inFence {
                end = lineEnd
                if isFence { inFence = false; close() }
            } else if trimmed.isEmpty {
                close()
            } else if trimmed.hasPrefix("#") {
                close()
                start = lineStart; end = lineEnd
                close()
            } else {
                if isFence { close(); inFence = true }
                if start == nil { start = lineStart }
                end = lineEnd
            }
            lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        close()
        return sections
    }

    /// The text with some sections replaced (by index into `sections(text)`). An empty
    /// replacement removes the section.
    public static func applying(_ edits: [Int: String], to text: String) -> String {
        let parts = sections(text)
        var result = text
        for (index, replacement) in edits.sorted(by: { $0.key > $1.key }) where parts.indices.contains(index) {
            // Ranges are replaced from the end, so the earlier ones stay valid.
            let range = parts[index].range
            let lower = result.index(result.startIndex, offsetBy: text.distance(from: text.startIndex, to: range.lowerBound))
            let upper = result.index(lower, offsetBy: text.distance(from: range.lowerBound, to: range.upperBound))
            result.replaceSubrange(lower..<upper, with: replacement.trimmingCharacters(in: .newlines))
        }
        return result
    }

    // MARK: Diff

    public enum Change: Equatable, Sendable {
        case same(String)
        case removed(String)
        case added(String)
        case changed(old: String, new: String)
    }

    /// What became of each section between `old` and `new`: kept, removed, added, or rewritten
    /// (a removed section followed by an added one).
    public static func diff(old: String, new: String) -> [Change] {
        let a = sections(old).map(\.text), b = sections(new).map(\.text)
        var changes: [Change] = []
        var removed: [String] = [], added: [String] = []
        func flush() {
            // A run of removed sections followed by added ones: paired in order as rewrites.
            let paired = min(removed.count, added.count)
            for k in 0..<paired { changes.append(.changed(old: removed[k], new: added[k])) }
            changes += removed.dropFirst(paired).map(Change.removed)
            changes += added.dropFirst(paired).map(Change.added)
            removed = []; added = []
        }
        for step in lcs(a, b) {
            switch step {
            case .same(let text): flush(); changes.append(.same(text))
            case .removed(let text):
                if !added.isEmpty { flush() }
                removed.append(text)
            case .added(let text): added.append(text)
            }
        }
        flush()
        return changes
    }

    public enum WordChange: Equatable, Sendable {
        case same(String), removed(String), added(String)
    }

    /// A rewritten section word by word, to mark what was taken out and what was put in. Kept
    /// readable: a word carries its trailing space, and a short unchanged run (two words or
    /// fewer) between changes joins the change, so a rewritten phrase reads as one struck-out
    /// phrase and one new phrase rather than a word salad.
    public static func wordDiff(old: String, new: String) -> [WordChange] {
        // Runs: unchanged text, or a change (what was taken out, what was put in).
        enum Run { case same([String]), change(removed: String, added: String) }
        var runs: [Run] = []
        func append(same token: String) {
            if case .same(let words)? = runs.last { runs[runs.count - 1] = .same(words + [token]) } else { runs.append(.same([token])) }
        }
        func append(removed: String = "", added: String = "") {
            if case .change(let r, let a)? = runs.last { runs[runs.count - 1] = .change(removed: r + removed, added: a + added) }
            else { runs.append(.change(removed: removed, added: added)) }
        }
        for step in lcs(tokens(old), tokens(new)) {
            switch step {
            case .same(let t): append(same: t)
            case .removed(let t): append(removed: t)
            case .added(let t): append(added: t)
            }
        }
        // Fold short unchanged runs that sit between two changes into them.
        var folded: [Run] = []
        for (index, run) in runs.enumerated() {
            if case .same(let words) = run, words.count <= 2, index > 0, index < runs.count - 1,
               case .change(let r, let a)? = folded.last {
                let text = words.joined()
                folded[folded.count - 1] = .change(removed: r + text, added: a + text)
                continue
            }
            if case .change(let r, let a) = run, case .change(let r0, let a0)? = folded.last {
                folded[folded.count - 1] = .change(removed: r0 + r, added: a0 + a)
                continue
            }
            folded.append(run)
        }
        return folded.flatMap { run -> [WordChange] in
            switch run {
            case .same(let words): return [.same(words.joined())]
            case .change(let removed, let added):
                return (removed.isEmpty ? [] : [.removed(removed)]) + (added.isEmpty ? [] : [.added(added)])
            }
        }
    }

    /// Words with the spaces after them ("its " is one token), leading spaces on their own.
    static func tokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for character in text {
            if !character.isWhitespace, let last = current.last, last.isWhitespace, current.contains(where: { !$0.isWhitespace }) {
                tokens.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private enum Step<T> { case same(T), removed(T), added(T) }

    private static func lcs<T: Equatable>(_ a: [T], _ b: [T]) -> [Step<T>] {
        let n = a.count, m = b.count
        var table = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var steps: [Step<T>] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                steps.append(.same(a[i])); i += 1; j += 1
            } else if i < n, j == m || table[i + 1][j] >= table[i][j + 1] {
                // On a tie the removal goes first, so a rewrite reads old then new.
                steps.append(.removed(a[i])); i += 1
            } else {
                steps.append(.added(b[j])); j += 1
            }
        }
        return steps
    }

    // MARK: What the agent reads

    /// A remark as a comment: the passage quoted (its first lines, shortened), then the remark.
    public static func remarkText(quote: String, remark: String) -> String {
        let lines = quote.split(separator: "\n", omittingEmptySubsequences: true).prefix(3).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.count > 160 ? String(trimmed.prefix(160)) + "…" : trimmed
        }
        let more = quote.split(separator: "\n", omittingEmptySubsequences: true).count > 3 ? ["…"] : []
        let quoted = (lines + more).map { "> \($0)" }.joined(separator: "\n")
        return quoted + "\n\n" + remark.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A comment written by `remarkText`: the quoted passage and the remark; nil for any other comment.
    public static func remark(in comment: String) -> (quote: String, remark: String)? {
        let lines = comment.split(separator: "\n", omittingEmptySubsequences: false)
        let quoteLines = lines.prefix { $0.hasPrefix("> ") || $0 == ">" }
        guard !quoteLines.isEmpty else { return nil }
        let quote = quoteLines.map { $0.dropFirst(min(2, $0.count)) }.joined(separator: "\n")
        let remark = lines.dropFirst(quoteLines.count).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remark.isEmpty else { return nil }
        return (quote, remark)
    }

    /// The section a remark's quote is about: the first one that holds its first quoted line.
    public static func section(for quote: String, in sections: [Section]) -> Int? {
        guard let first = quote.split(separator: "\n").first.map({ squeeze(String($0)).replacingOccurrences(of: "…", with: "") }),
              !first.isEmpty else { return nil }
        return sections.firstIndex { squeeze($0.text).contains(first) }
    }

    private static func squeeze(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The text of the comment that carries edits: what changed, as a diff an agent can apply.
    public static func editsText(file: String, attachment: String, old: String, new: String, note: String? = nil) -> String {
        var hunks: [String] = []
        for change in diff(old: old, new: new) {
            switch change {
            case .same: continue
            case .removed(let text): hunks.append(lines(text, "-"))
            case .added(let text): hunks.append(lines(text, "+"))
            case .changed(let a, let b): hunks.append(lines(a, "-") + "\n" + lines(b, "+"))
            }
        }
        let count = hunks.count
        var text = "Suggested edits to \((file as NSString).lastPathComponent) (\(count) change\(count == 1 ? "" : "s")); the whole edited file is \(attachment)."
        if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty { text += "\n\n" + note }
        return text + "\n\n```diff\n" + hunks.joined(separator: "\n@@\n") + "\n```"
    }

    private static func lines(_ text: String, _ mark: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { "\(mark) \($0)" }.joined(separator: "\n")
    }
}

extension ReviewDocument {
    /// A comment's text as a comment list shows it: an edits comment by its first line (the
    /// diff is shown on the document), any other comment whole.
    public static func shownText(_ text: String, attachment: String?) -> String {
        guard isEditedCopy(attachment) else { return text }
        return text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
    }
}

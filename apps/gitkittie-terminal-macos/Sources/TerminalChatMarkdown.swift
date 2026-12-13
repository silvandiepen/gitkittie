import Foundation

/// A block of an agent's Markdown answer, in the order it was written.
enum ChatMarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bullet([String])
    case numbered([String])
    case code(language: String?, text: String)
    case table(headers: [String], rows: [[String]])
    case rule
}

/// Splits agent output into the blocks the Chat view renders.
///
/// This is the single entry point the views depend on. It is deliberately not a CommonMark
/// implementation: a native Swift build of the Nizel core is planned to replace it, and the views
/// only know `ChatMarkdown.blocks(from:)` and `ChatMarkdownBlock`, so the swap touches this file
/// alone. It covers what agents emit (headings, paragraphs, lists, fenced code, tables, rules) and
/// leaves inline emphasis to `AttributedString`. Whatever it does not recognise stays literal text:
/// losing a line of an answer is worse than showing it plainly. Images have no block of their own;
/// a picture is shown as the link to it.
enum ChatMarkdown {
    static func blocks(from source: String) -> [ChatMarkdownBlock] {
        var blocks: [ChatMarkdownBlock] = []
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        var paragraph: [String] = []

        func flushParagraph() {
            let text = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            paragraph.removeAll()
            if !text.isEmpty { blocks.append(.paragraph(text)) }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let fence = String(trimmed.prefix(3))
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    body.append(lines[index])
                    index += 1
                }
                // A run that ends without its closing fence still has content worth showing, so the
                // block closes at the end of the text.
                index += 1
                blocks.append(.code(language: language.isEmpty ? nil : language, text: body.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty { flushParagraph(); index += 1; continue }

            if isRule(trimmed) { flushParagraph(); blocks.append(.rule); index += 1; continue }

            if let image = imageLink(trimmed) {
                flushParagraph()
                blocks.append(.paragraph(image))
                index += 1
                continue
            }

            if let heading = heading(trimmed) { flushParagraph(); blocks.append(heading); index += 1; continue }

            if isTableRow(trimmed), index + 1 < lines.count, isTableDivider(lines[index + 1]) {
                flushParagraph()
                let headers = cells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, isTableRow(lines[index].trimmingCharacters(in: .whitespaces)) {
                    rows.append(cells(lines[index].trimmingCharacters(in: .whitespaces)))
                    index += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            if bulletBody(trimmed) != nil {
                flushParagraph()
                var items: [String] = []
                while index < lines.count, let item = bulletBody(lines[index].trimmingCharacters(in: .whitespaces)) {
                    items.append(item)
                    index += 1
                }
                blocks.append(.bullet(items))
                continue
            }

            if numberedBody(trimmed) != nil {
                flushParagraph()
                var items: [String] = []
                while index < lines.count, let item = numberedBody(lines[index].trimmingCharacters(in: .whitespaces)) {
                    items.append(item)
                    index += 1
                }
                blocks.append(.numbered(items))
                continue
            }

            paragraph.append(line)
            index += 1
        }
        flushParagraph()
        return blocks
    }

    private static func heading(_ line: String) -> ChatMarkdownBlock? {
        guard line.hasPrefix("#") else { return nil }
        let hashes = line.prefix { $0 == "#" }.count
        guard hashes <= 6, line.dropFirst(hashes).hasPrefix(" ") else { return nil }
        return .heading(level: hashes, text: String(line.dropFirst(hashes)).trimmingCharacters(in: .whitespaces))
    }

    /// A line that is nothing but `![alt](source)`, rewritten as the link `[alt](source)`.
    private static func imageLink(_ line: String) -> String? {
        guard line.hasPrefix("!["), let close = line.firstIndex(of: "]"),
              line[line.index(after: close)...].hasPrefix("("), line.hasSuffix(")") else { return nil }
        let alt = String(line[line.index(line.startIndex, offsetBy: 2)..<close])
        let source = String(line[line.index(close, offsetBy: 2)..<line.index(before: line.endIndex)])
            .trimmingCharacters(in: .whitespaces)
        guard !source.isEmpty, !source.contains(" "), !source.contains(")") else { return nil }
        return "[\(alt.isEmpty ? source : alt)](\(source))"
    }

    private static func isRule(_ line: String) -> Bool {
        let stripped = line.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy { $0 == "-" } || stripped.allSatisfy { $0 == "*" } || stripped.allSatisfy { $0 == "_" }
    }

    private static func bulletBody(_ line: String) -> String? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func numberedBody(_ line: String) -> String? {
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    private static func isTableRow(_ line: String) -> Bool {
        line.hasPrefix("|") && line.dropFirst().contains("|")
    }

    private static func isTableDivider(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard isTableRow(trimmed) else { return false }
        return cells(trimmed).allSatisfy { cell in
            let stripped = cell.replacingOccurrences(of: " ", with: "")
            return !stripped.isEmpty && stripped.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    private static func cells(_ line: String) -> [String] {
        var body = line
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        return body.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

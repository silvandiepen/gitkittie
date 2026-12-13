import Foundation

/// A choice in a recognized agent prompt in the live terminal viewport.
struct TerminalChoicePrompt: Equatable {
    enum Submission { case number, confirmation }

    struct Option: Equatable, Identifiable {
        let id: Int
        var label: String
        let selected: Bool
    }

    let progress: String
    let question: String
    let options: [Option]
    let submission: Submission

    static func detect(in screen: [String], agent: TerminalAgentName) -> Self? {
        var lines = screen.map { $0.trimmingCharacters(in: .whitespaces) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        // An externally configured tmux server may show its standard status line.
        if lines.last?.prefixMatch(of: #/\[[^\]]+\]\s+\d+:/#) != nil { lines.removeLast() }
        guard let last = lines.indices.last else { return nil }
        switch agent {
        case .codex:
            return codexPicker(screen: screen, lines: lines, footer: last)
                ?? codexQuestion(screen: screen, lines: lines)
        case .claude:
            return claudeTrust(lines: lines, footer: last)
        default:
            return nil
        }
    }

    private static func codexPicker(screen: [String], lines: [String], footer: Int) -> Self? {
        let isHeading: (String) -> Bool
        switch lines[footer].lowercased() {
        case "enter select · esc back":
            isHeading = { $0 == "Select Model and Effort" || $0 == "Select Model" }
        case "enter default · s session · esc back":
            isHeading = { $0.hasPrefix("Select Reasoning Level for ") }
        case "press enter to confirm or esc to cancel":
            isHeading = { ["Would you like to run the following command?",
                           "Would you like to make the following edits?",
                           "Would you like to grant these permissions?"].contains($0) }
        default:
            return nil
        }
        guard let heading = lines[..<footer].lastIndex(where: isHeading),
              let result = numberedOptions(screen: screen, lines: lines, body: (heading + 1)..<footer) else {
            return nil
        }
        let context = lines[(heading + 1)..<result.first].filter { !$0.isEmpty && $0 != "↑" }
        return Self(progress: "", question: ([lines[heading]] + context).joined(separator: "\n"),
                    options: result.options, submission: .confirmation)
    }

    private static func claudeTrust(lines: [String], footer: Int) -> Self? {
        guard lines[footer] == "Enter to confirm · Esc to cancel",
              let heading = lines[..<footer].lastIndex(of: "Accessing workspace:"),
              let separator = lines[heading..<footer].lastIndex(of: "Security guide") else { return nil }
        let choices = lines[(separator + 1)..<footer].filter { !$0.isEmpty }
        guard choices.count == 2 else { return nil }
        let options = choices.enumerated().map { index, row in
            let selected = row.hasPrefix("❯ ")
            return Option(id: index + 1, label: selected ? String(row.dropFirst(2)) : row, selected: selected)
        }
        guard options.map(\.label) == ["No, exit", "Yes, I trust this folder"],
              options.filter(\.selected).count == 1 else { return nil }
        let context = lines[heading..<separator].filter { !$0.isEmpty }
        return Self(progress: "", question: context.joined(separator: "\n"),
                    options: options, submission: .confirmation)
    }

    private static func codexQuestion(screen: [String], lines: [String]) -> Self? {
        guard let heading = lines.lastIndex(where: {
            $0.wholeMatch(of: #/Question \d+\/\d+(?: \(\d+ unanswered\))?(?: · auto-resolves in .+)?/#) != nil
        }),
        let footer = lines[(heading + 1)...].lastIndex(where: {
            $0.hasPrefix("tab to add notes") || $0.prefixMatch(of: #/option \d+\/\d+\s+\|/#) != nil
        }) else { return nil }

        let tips = lines[footer...].joined(separator: " ")
            .split { $0.isWhitespace || $0 == "|" }.joined(separator: " ")
        guard tips.wholeMatch(of: #/(?:option \d+\/\d+ )?tab to add notes enter to submit (?:answer|all)(?: ←\/→ to navigate questions)? esc to interrupt/#) != nil
        else { return nil }

        let body = (heading + 1)..<footer
        guard let result = numberedOptions(screen: screen, lines: lines, body: body) else { return nil }
        let question = lines[body.lowerBound..<result.first].filter { !$0.isEmpty }.joined(separator: " ")
        guard !question.isEmpty else { return nil }
        let progress = lines[heading].components(separatedBy: " · ").first ?? lines[heading]
        return Self(progress: progress, question: question, options: result.options, submission: .number)
    }

    private static func numberedOptions(screen: [String], lines: [String], body: Range<Int>) -> (first: Int, options: [Option])? {
        let rowPattern = #/(\s*(?:(›)\s+)?)([1-9])\.\s+(\S.*)/#
        let rows = body.compactMap { index -> (index: Int, column: Int, option: Option)? in
            guard let row = screen[index].wholeMatch(of: rowPattern), let number = Int(row.3) else { return nil }
            return (index, row.1.count, Option(id: number, label: compact(row.4), selected: row.2 != nil))
        }
        let selected = rows.filter { $0.option.selected }
        guard selected.count == 1, let column = selected.first?.column else { return nil }
        let optionRows = rows.filter { $0.column == column }
        guard optionRows.count >= 2, let firstOption = optionRows.first?.index else { return nil }
        var options: [Option] = []
        for (offset, row) in optionRows.enumerated() {
            if let last = options.last, row.option.id != last.id + 1 { return nil }
            let end = offset + 1 < optionRows.count ? optionRows[offset + 1].index : body.upperBound
            var option = row.option
            for index in (row.index + 1)..<end where !lines[index].isEmpty && lines[index] != "↓" {
                // A wrapped description starts after the number column.
                guard screen[index].prefix(while: \.isWhitespace).count > column else { return nil }
                option.label += " " + compact(lines[index])
            }
            options.append(option)
        }
        return (firstOption, options)
    }

    private static func compact(_ text: some StringProtocol) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

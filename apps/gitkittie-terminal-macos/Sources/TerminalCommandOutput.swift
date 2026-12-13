import Foundation

struct TerminalCommandOutput {
    struct Line {
        let text: String
        var wrapped = false
    }

    let title: String
    let rows: Range<Int>

    static func blocks(in lines: [Line]) -> [Self] {
        var result: [Self] = []
        var index = 0
        while index < lines.count {
            let start = index
            let line = lines[index]
            index += 1
            guard !line.wrapped, let marker = line.text.first, marker == "•" || marker == "◦",
                  line.text.dropFirst().first == " " else { continue }
            let title = String(line.text.dropFirst(2))
            guard title.hasPrefix("Ran ") || title == "Explored" || title.hasPrefix("Explored ") else { continue }

            while index < lines.count && lines[index].wrapped { index += 1 }
            var firstOutput = index
            while firstOutput < lines.count && lines[firstOutput].text.hasPrefix("  ") {
                let content = lines[firstOutput].text.dropFirst(2)
                if content.trimmingCharacters(in: .whitespaces).isEmpty || content.first == "└" { break }
                firstOutput += 1
            }
            if firstOutput < lines.count && lines[firstOutput].text.hasPrefix("  └") {
                index = firstOutput + 1
                while index < lines.count && (lines[index].wrapped || (lines[index].text.hasPrefix("    ")
                    && !lines[index].text.trimmingCharacters(in: .whitespaces).isEmpty)) {
                    index += 1
                }
            }
            result.append(Self(title: title, rows: start..<index))
        }
        return result
    }
}

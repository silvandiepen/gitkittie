import Foundation
import Observation

/// One thing the command palette can do. Commands are plain values built from what the app already offers; views
/// contribute them (the browser for hosts and sessions, the open session pane for that session), and the palette only
/// searches and runs them.
struct PaletteCommand: Identifiable {
    /// Stable across rebuilds, so a recently used command can be found again.
    let id: String
    var title: String
    var subtitle: String?
    /// An SF Symbol name.
    var icon: String
    /// Extra words the command is found by, beyond its title and subtitle.
    var keywords: [String] = []
    /// The command's keyboard shortcut as it is written in menus ("⌘K"), shown right-aligned. nil when it has none.
    var shortcut: String?
    /// Evaluated whenever the list is built: a command that does not apply right now is hidden, not greyed out.
    var isAvailable: () -> Bool = { true }
    var perform: () -> Void
}

/// Searching and ordering of palette commands. Pure functions of their inputs, so they can be tested without a view.
enum PaletteMatcher {
    /// The available commands that match `query`, best first. An empty query lists recently used commands (most recent
    /// first), then the rest in the order they were registered.
    static func rank(query: String, commands: [PaletteCommand], recents: [String] = []) -> [PaletteCommand] {
        let available = commands.filter { $0.isAvailable() }
        let tokens = tokens(of: query)
        if tokens.isEmpty {
            let byID = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let recent = recents.compactMap { byID[$0] }
            let recentIDs = Set(recent.map(\.id))
            return recent + available.filter { !recentIDs.contains($0.id) }
        }
        var scored: [(command: PaletteCommand, score: Int, order: Int)] = []
        for (order, command) in available.enumerated() {
            guard let value = score(tokens: tokens, for: command) else { continue }
            let recency = recents.firstIndex(of: command.id).map { max(0, 40 - $0 * 5) } ?? 0
            scored.append((command, value + recency, order))
        }
        return scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.command.title.count != $1.command.title.count { return $0.command.title.count < $1.command.title.count }
            return $0.order < $1.order
        }.map(\.command)
    }

    /// Every word of the query has to match something in the command; the score adds up the best match of each.
    static func score(tokens: [String], for command: PaletteCommand) -> Int? {
        let title = fold(command.title)
        let subtitle = command.subtitle.map(fold)
        let keywords = command.keywords.map(fold)
        var total = 0
        for token in tokens {
            var best: Int?
            func consider(_ value: Int?, weight: Int) {
                guard let value else { return }
                best = max(best ?? 0, value * weight)
            }
            consider(match(token, in: title, allowSubsequence: true), weight: 3)
            for keyword in keywords { consider(match(token, in: keyword, allowSubsequence: true), weight: 2) }
            if let subtitle { consider(match(token, in: subtitle, allowSubsequence: false), weight: 1) }
            guard let best else { return nil }
            total += best
        }
        return total
    }

    /// How well one word matches a text: whole text, prefix, start of a word, anywhere, then letters in order.
    static func match(_ token: String, in text: String, allowSubsequence: Bool) -> Int? {
        if text == token { return 1000 }
        if text.hasPrefix(token) { return 800 }
        if let range = text.range(of: token) {
            let startsWord = range.lowerBound == text.startIndex
                || !text[text.index(before: range.lowerBound)].isLetter && !text[text.index(before: range.lowerBound)].isNumber
            return startsWord ? 600 : 400
        }
        guard allowSubsequence, token.count >= 2 else { return nil }
        // Letters in order ("ngs" finds "New Git Session"), as long as they stay reasonably close together.
        var remaining = token[...]
        var first: String.Index?
        var last = text.startIndex
        for index in text.indices {
            guard let wanted = remaining.first else { break }
            if text[index] == wanted {
                if first == nil { first = index }
                last = index
                remaining = remaining.dropFirst()
            }
        }
        guard remaining.isEmpty, let first else { return nil }
        let span = text.distance(from: first, to: last) + 1
        guard span <= token.count * 2 + 2 else { return nil }
        return max(10, 150 - (span - token.count) * 8)
    }

    static func tokens(of query: String) -> [String] {
        fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Case and accents do not matter when searching.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

/// The commands the person ran last, most recent first.
struct PaletteRecents: Equatable {
    static let limit = 8
    static let storageKey = "terminal.palette.recents"

    private(set) var ids: [String]

    init(ids: [String] = []) { self.ids = Array(ids.prefix(Self.limit)) }

    /// This command moves to the front; a command already in the list is not repeated.
    func recording(_ id: String) -> PaletteRecents {
        PaletteRecents(ids: [id] + ids.filter { $0 != id })
    }

    static func load(_ defaults: UserDefaults = .standard) -> PaletteRecents {
        PaletteRecents(ids: defaults.stringArray(forKey: storageKey) ?? [])
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(ids, forKey: Self.storageKey)
    }
}

/// Where the open session pane puts the commands that only it can run (change the mode, answer an approval, toggle
/// Changes), so the palette lists them with the browser's own. The owner token keeps a pane that is going away from
/// removing the commands of the one that replaced it.
@MainActor @Observable final class TerminalPaletteRegistry {
    private(set) var sessionCommands: [PaletteCommand] = []
    @ObservationIgnored private var owner: UUID?
    /// Opens the palette; set by the browser so the session pane's menu can offer it on iOS, where the pane hides the sidebar.
    @ObservationIgnored var open: (() -> Void)?

    func setSessionCommands(_ commands: [PaletteCommand], owner: UUID) {
        self.owner = owner
        sessionCommands = commands
    }

    func clearSessionCommands(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        sessionCommands = []
    }
}

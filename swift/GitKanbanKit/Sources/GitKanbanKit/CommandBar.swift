import Foundation
import GitKittieKit

// The command bar (⌘K, GKT-017): one field that finds tasks on every loaded board, in any word
// order, and runs commands. The search sits behind `CommandSearchProvider`, so a SQLite FTS
// index can take over from the in-memory one without the bar changing.

/// Text as the matcher sees it: lower case, without accents or width differences.
public enum SearchFolding {
    public static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
    }
    /// The words of a query, folded.
    public static func words(_ query: String) -> [String] {
        fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}

/// One task as the search sees it.
public struct SearchableCard: Equatable, Sendable, Identifiable {
    public var id: String { "\(boardKey)|\(cardID)" }
    public var cardID: String
    public var title: String
    public var body: String
    /// Labels, assignee, priority, type, epic, other scalar fields.
    public var fields: [String]
    public var laneName: String
    public var boardName: String
    /// "repoID|folder"
    public var boardKey: String

    public init(cardID: String, title: String, body: String = "", fields: [String] = [], laneName: String = "", boardName: String = "", boardKey: String = "") {
        self.cardID = cardID; self.title = title; self.body = body; self.fields = fields
        self.laneName = laneName; self.boardName = boardName; self.boardKey = boardKey
    }

    public init(_ card: Card, lane: String, board: String, boardKey: String) {
        let f = card.fields
        var values = f.tags + [f.assignee, f.priority, f.type, f.epic, f.product].compactMap { $0 }
        for (_, value) in f.metadata.sorted(by: { $0.key < $1.key }) { values.append(String(describing: value)) }
        self.init(cardID: f.id, title: f.title, body: card.body, fields: values, laneName: lane, boardName: board, boardKey: boardKey)
    }
}

/// A search hit.
public struct CommandSearchHit: Equatable, Sendable, Identifiable {
    public var card: SearchableCard
    public var score: Int
    public var id: String { card.id }
}

/// Where task search comes from. The in-memory matcher is one; a database with full-text
/// search can be another.
public protocol CommandSearchProvider: Sendable {
    func search(_ query: String, limit: Int) -> [CommandSearchHit]
}

/// Every word of the query has to appear somewhere in the task, in any order, ignoring case
/// and accents. Ranked: an id hit, then the title (a start of a word, then anywhere), then
/// labels and fields, then the board and lane, then the text.
public struct InMemoryCommandSearch: CommandSearchProvider {
    public var cards: [SearchableCard]
    public init(cards: [SearchableCard]) { self.cards = cards }

    public func search(_ query: String, limit: Int = 30) -> [CommandSearchHit] {
        let words = SearchFolding.words(query)
        guard !words.isEmpty else { return [] }
        var hits: [CommandSearchHit] = []
        for card in cards {
            if let score = Self.score(card, words) { hits.append(CommandSearchHit(card: card, score: score)) }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.card.cardID.localizedStandardCompare($1.card.cardID) == .orderedAscending }
        return Array(hits.prefix(limit))
    }

    static func score(_ card: SearchableCard, _ words: [String]) -> Int? {
        let id = SearchFolding.fold(card.cardID), title = SearchFolding.fold(card.title)
        let fields = SearchFolding.fold(card.fields.joined(separator: " "))
        let place = SearchFolding.fold(card.boardName + " " + card.laneName)
        let body = SearchFolding.fold(card.body)
        var total = 0
        for word in words {
            let best: Int
            if id == word { best = 100 }
            else if id.hasPrefix(word) { best = 80 }
            else if id.contains(word) { best = 60 }
            else if title.hasPrefix(word) || title.contains(" " + word) { best = 40 }
            else if title.contains(word) { best = 30 }
            else if fields.contains(word) { best = 20 }
            else if place.contains(word) { best = 10 }
            else if body.contains(word) { best = 5 }
            else { return nil }
            total += best
        }
        return total
    }
}

/// What a row of the bar does.
public enum CommandBarAction: Equatable, Sendable {
    case openCard(boardKey: String, cardID: String)
    case newTask
    case goToBoard(boardKey: String)
    case moveSelected(laneID: String)
    case moveSelectedDone
    case toggleTheme
    case openReviews
    case openAllTasks
    case openDocs
}

public struct CommandBarItem: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var subtitle: String
    public var symbol: String
    public var action: CommandBarAction
    public var isCommand: Bool
}

/// The items the bar shows: recent ones for an empty query, else commands and tasks that match.
public enum CommandBarCatalog {
    /// Commands that exist right now: moving needs a selected card, lanes need an open board.
    public static func commands(boards: [(key: String, name: String)], lanes: [Lane], hasSelectedCard: Bool) -> [CommandBarItem] {
        var items: [CommandBarItem] = [
            .init(id: "cmd:new", title: "New Task", subtitle: "Command", symbol: "plus", action: .newTask, isCommand: true),
            .init(id: "cmd:all", title: "Open Home", subtitle: "Command", symbol: "tray.full", action: .openAllTasks, isCommand: true),
            .init(id: "cmd:reviews", title: "Open Reviews", subtitle: "Command", symbol: "checkmark.bubble", action: .openReviews, isCommand: true),
            .init(id: "cmd:theme", title: "Toggle Theme", subtitle: "Command", symbol: "circle.lefthalf.filled", action: .toggleTheme, isCommand: true),
        ]
        items += boards.map { .init(id: "board:\($0.key)", title: "Go to \($0.name)", subtitle: "Board", symbol: "square.stack.3d.up", action: .goToBoard(boardKey: $0.key), isCommand: true) }
        if hasSelectedCard {
            items.append(.init(id: "cmd:done", title: "Move selected card to Done", subtitle: "Command", symbol: "checkmark.circle", action: .moveSelectedDone, isCommand: true))
            items += lanes.filter { !$0.folder.isEmpty }.map {
                .init(id: "lane:\($0.id)", title: "Move selected card to \($0.name)", subtitle: "Command", symbol: "arrow.right.square", action: .moveSelected(laneID: $0.id), isCommand: true)
            }
        }
        return items
    }

    /// Commands whose title holds every word of the query.
    public static func filter(_ items: [CommandBarItem], query: String) -> [CommandBarItem] {
        let words = SearchFolding.words(query)
        guard !words.isEmpty else { return items }
        return items.filter { item in
            let title = SearchFolding.fold(item.title)
            return words.allSatisfy { title.contains($0) }
        }
    }

    /// Hits as rows.
    public static func rows(_ hits: [CommandSearchHit]) -> [CommandBarItem] {
        hits.map {
            .init(id: "card:\($0.card.id)", title: "\($0.card.cardID)  \($0.card.title)",
                  subtitle: [$0.card.boardName, $0.card.laneName].filter { !$0.isEmpty }.joined(separator: " · "),
                  symbol: "doc.text", action: .openCard(boardKey: $0.card.boardKey, cardID: $0.card.cardID), isCommand: false)
        }
    }

    /// `items` with the recently used ones (by id, newest first) in front, the rest in order.
    public static func recentFirst(_ items: [CommandBarItem], recents: [String]) -> [CommandBarItem] {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let recent = recents.compactMap { byID[$0] }
        let seen = Set(recent.map(\.id))
        return recent + items.filter { !seen.contains($0.id) }
    }
}

/// The last things run from the bar, kept per device.
public struct CommandBarRecents {
    public static let key = "tasks.commandBar.recents"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var ids: [String] { defaults.stringArray(forKey: Self.key) ?? [] }
    public func record(_ id: String, limit: Int = 12) {
        defaults.set(Array(([id] + ids.filter { $0 != id }).prefix(limit)), forKey: Self.key)
    }
}

extension AppModel {
    /// Tasks of every board that is loaded: the open one (all lanes), the ones seen this
    /// session, and the open tasks All Tasks read.
    public func searchableCards() -> [SearchableCard] {
        var seen = Set<String>()
        var result: [SearchableCard] = []
        func add(_ board: LoadedBoard, repoID: String, folder: String, name: String) {
            let key = "\(repoID)|\(folder)"
            for column in board.columns {
                for card in column.cards where seen.insert("\(key)|\(card.id)").inserted {
                    result.append(SearchableCard(card, lane: column.lane.name, board: name, boardKey: key))
                }
            }
            for card in board.uncategorised where seen.insert("\(key)|\(card.id)").inserted {
                result.append(SearchableCard(card, lane: "", board: name, boardKey: key))
            }
        }
        func name(_ repoID: String, _ folder: String) -> String {
            addedRepos.first { $0.id == repoID }?.boards.first { $0.folder == folder }?.name ?? folder
        }
        if let board, let repo = activeRepo, let folder = activeBoardFolder { add(board, repoID: repo.id, folder: folder, name: name(repo.id, folder)) }
        for (key, cached) in boardCache {
            guard let split = key.range(of: "|") else { continue }
            let repoID = String(key[..<split.lowerBound]), folder = String(key[split.upperBound...])
            add(cached.board, repoID: repoID, folder: folder, name: name(repoID, folder))
        }
        for group in allTasks {
            let key = "\(group.repo.id)|\(group.board.folder)"
            for task in group.open where seen.insert("\(key)|\(task.card.id)").inserted {
                result.append(SearchableCard(task.card, lane: task.lane.name, board: group.board.name, boardKey: key))
            }
        }
        return result
    }

    /// The bar's rows for `query`.
    public func commandBarItems(_ query: String, search: CommandSearchProvider? = nil, recents: [String] = []) -> [CommandBarItem] {
        let boards = boardShortcutTargets.map { (key: "\($0.repo.id)|\($0.board.folder)", name: $0.board.name) }
        let commands = CommandBarCatalog.commands(boards: boards, lanes: board?.config.lanes ?? [], hasSelectedCard: selectedCard != nil)
        guard !SearchFolding.words(query).isEmpty else { return CommandBarCatalog.recentFirst(commands, recents: recents) }
        let provider = search ?? InMemoryCommandSearch(cards: searchableCards())
        return CommandBarCatalog.filter(commands, query: query) + CommandBarCatalog.rows(provider.search(query, limit: 30))
    }

    /// Run a row. Moves and board changes happen here; the theme toggle is the app's, so it
    /// is returned to the caller as `false`.
    @discardableResult
    public func runCommandBar(_ item: CommandBarItem) async -> Bool {
        switch item.action {
        case .openCard(let key, let cardID):
            guard let split = key.range(of: "|"),
                  let repo = addedRepos.first(where: { $0.id == String(key[..<split.lowerBound]) }),
                  let board = repo.boards.first(where: { $0.folder == String(key[split.upperBound...]) }) else { return true }
            await showBoard(repo, board)
            if let card = allCards.first(where: { $0.id == cardID }) { selectedCard = card }
        case .goToBoard(let key):
            if let split = key.range(of: "|"),
               let repo = addedRepos.first(where: { $0.id == String(key[..<split.lowerBound]) }),
               let board = repo.boards.first(where: { $0.folder == String(key[split.upperBound...]) }) { await showBoard(repo, board) }
        case .newTask: requestNewTask()
        case .moveSelected(let id):
            if let lane = board?.config.lanes.first(where: { $0.id == id }) { await moveSelectedCard(to: lane) }
        case .moveSelectedDone: await moveSelectedCardToDone()
        case .openAllTasks: showAllTasksHome()
        case .openReviews: isShowingAllTasks = false; isShowingDocs = false; isShowingAgentUpdates = false; reviewsFocusBoard = nil; isShowingReviews = true
        case .openDocs: isShowingDocs = true
        case .toggleTheme: return false
        }
        return true
    }
}

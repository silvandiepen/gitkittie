import Foundation

/// A board pinned at the top of the project list, with the repo it belongs to (GITKITTIE-153).
public struct FavoriteBoard: Identifiable, Hashable, Sendable {
    public var repo: AddedRepo
    public var board: SelectedBoard
    /// Repo and board: two repos may hold a board of the same folder.
    public var id: String { "\(repo.id)|\(board.folder)" }

    /// Every favourite of `repos`: by name, A to Z, ignoring case; the same name by repo,
    /// then folder, so the order never shuffles between launches.
    public static func ordered(_ repos: [AddedRepo]) -> [FavoriteBoard] {
        repos.flatMap { repo in repo.boards.filter(\.isFavorite).map { FavoriteBoard(repo: repo, board: $0) } }
            .sorted { a, b in
                let byName = a.board.name.localizedCaseInsensitiveCompare(b.board.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                let byRepo = a.repo.id.localizedCaseInsensitiveCompare(b.repo.id)
                if byRepo != .orderedSame { return byRepo == .orderedAscending }
                return a.board.folder < b.board.folder
            }
    }
}

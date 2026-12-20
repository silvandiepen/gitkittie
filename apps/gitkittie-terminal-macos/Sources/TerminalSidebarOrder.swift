import Foundation
import SwiftUI

/// The colours a sidebar folder can take. Stored by name so the palette can change without breaking saved folders.
enum TerminalFolderColor: String, Codable, CaseIterable {
    case red, orange, yellow, green, teal, blue, purple, pink

    var label: String { rawValue.capitalized }

    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .teal: .teal
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        }
    }
}

/// What the session list shows. Chosen per device; the favourites themselves are shared through each host.
enum TerminalSidebarView: String, CaseIterable, Identifiable {
    /// Sessions under their device, in folders and in the shared order.
    case devices
    /// Every session in one list, most recently used first.
    case recent
    /// Every session in one list, by name.
    case alphabetical
    /// The favourite sessions of every device in one list, by name.
    case favorites

    var id: Self { self }

    var title: String {
        switch self {
        case .devices: "By Device"
        case .recent: "Recent"
        case .alphabetical: "A to Z"
        case .favorites: "Favorites"
        }
    }

    var icon: String {
        switch self {
        case .devices: "desktopcomputer"
        case .recent: "clock"
        case .alphabetical: "textformat.abc"
        case .favorites: "star"
        }
    }

    /// The sessions this view lists, across `hosts`, in its order. `.devices` has its own layout and lists none here.
    static func entries(_ view: TerminalSidebarView, hosts: [TerminalHost], sessions: (TerminalHost) -> [TerminalSession],
                        isFavorite: (TerminalSession, TerminalHost) -> Bool) -> [(host: TerminalHost, session: TerminalSession)] {
        guard view != .devices else { return [] }
        typealias Entry = (host: TerminalHost, session: TerminalSession)
        var all: [Entry] = hosts.flatMap { host in sessions(host).map { (host: host, session: $0) } }
        if view == .favorites { all = all.filter { isFavorite($0.session, $0.host) } }
        func before(_ a: Entry, _ b: Entry) -> Bool? {
            if view == .recent, (a.session.last_used_at ?? 0) != (b.session.last_used_at ?? 0) {
                return (a.session.last_used_at ?? 0) > (b.session.last_used_at ?? 0)
            }
            let byName = a.session.name.localizedStandardCompare(b.session.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            let byHost = a.host.name.localizedStandardCompare(b.host.name)
            return byHost == .orderedSame ? nil : byHost == .orderedAscending
        }
        let indexed: [(offset: Int, element: Entry)] = Array(all.enumerated()).map { (offset: $0.offset, element: $0.element) }
        return indexed.sorted { left, right in before(left.element, right.element) ?? (left.offset < right.offset) }
            .map(\.element)
    }
}

/// The menu behind a session's name in its header: a short list of the agents worked with most recently, and the way
/// to every session (the command palette, which searches them all).
struct TerminalSwitcher {
    static let limit = 5
    let choices: [TerminalSwitchChoice]
    let showAll: () -> Void
}

struct TerminalSwitchChoice: Identifiable {
    let id: String
    let name: String
    /// The device (when there are several) and what the agent is working on.
    let detail: String?
    let open: () -> Void
}

/// A named folder of sessions under a host in the sidebar.
struct TerminalSidebarFolder: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var color: TerminalFolderColor?

    var token: [String] { TerminalSidebarOrder.token(id) }
}

extension TerminalSession {
    /// What the sidebar remembers a session by: the first session of its restore chain when the host names one (so a
    /// restored session keeps its folder), else its own identity.
    var folderKey: String {
        lineage.map { "restore:\($0)" } ?? "session:" + stableIdentity.joined(separator: "\u{1F}")
    }
}

/// How the sidebar is arranged on this device: device order, session order, the folders under each host and its favourites.
///
/// Kept on the device as a cache of what the host shares (see TerminalSidebarSync.swift): the host stores the folders,
/// their members and the order, and every paired device adopts them. An older host stores none, so there they stay
/// per device. Collapsed state is always per device. `sessions` is one order for a host's folders and sessions together: a session is `stableIdentity`,
/// a folder is `["folder", id]`. What is shown at the top of a host is its folders and ungrouped sessions in that order;
/// a folder's sessions follow it in the same order.
struct TerminalSidebarOrder: Codable {
    var devices: [UUID] = []
    private var sessions: [UUID: [[String]]] = [:]
    private var folderLists: [UUID: [TerminalSidebarFolder]] = [:]
    /// Per host: session `folderKey` to the folder holding it. Entries outlive the session, so a restored one is found.
    private var membership: [UUID: [String: UUID]] = [:]
    /// Per host: the `folderKey`s of its favourite sessions, in the order they were marked.
    private var favorites: [UUID: [String]] = [:]
    var collapsedFolders: Set<UUID> = []

    init() {}

    private enum CodingKeys: String, CodingKey { case devices, sessions, folderLists, membership, favorites, collapsedFolders, migratedHosts }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        devices = try values.decodeIfPresent([UUID].self, forKey: .devices) ?? []
        sessions = try values.decodeIfPresent([UUID: [[String]]].self, forKey: .sessions) ?? [:]
        folderLists = try values.decodeIfPresent([UUID: [TerminalSidebarFolder]].self, forKey: .folderLists) ?? [:]
        membership = try values.decodeIfPresent([UUID: [String: UUID]].self, forKey: .membership) ?? [:]
        favorites = try values.decodeIfPresent([UUID: [String]].self, forKey: .favorites) ?? [:]
        collapsedFolders = try values.decodeIfPresent(Set<UUID>.self, forKey: .collapsedFolders) ?? []
        migratedHosts = try values.decodeIfPresent(Set<UUID>.self, forKey: .migratedHosts) ?? []
    }

    static func token(_ folder: UUID) -> [String] { ["folder", folder.uuidString] }

    func orderedDevices(_ hosts: [TerminalHost]) -> [TerminalHost] {
        ordered(hosts, by: devices, key: \.id)
    }

    func orderedSessions(_ items: [TerminalSession], on hostID: UUID) -> [TerminalSession] {
        ordered(items, by: sessions[hostID, default: []], key: \.stableIdentity)
    }

    // MARK: Folders

    func folders(on hostID: UUID) -> [TerminalSidebarFolder] {
        ordered(folderLists[hostID, default: []], by: sessions[hostID, default: []], key: \.token)
    }

    func folder(_ id: UUID, on hostID: UUID) -> TerminalSidebarFolder? {
        folderLists[hostID]?.first { $0.id == id }
    }

    /// The folder holding `session`, when it still exists.
    func folder(of session: TerminalSession, on hostID: UUID) -> UUID? {
        guard let id = membership[hostID]?[session.folderKey], folderLists[hostID]?.contains(where: { $0.id == id }) == true
        else { return nil }
        return id
    }

    /// Adds a folder at the top of the host's list and returns its id.
    @discardableResult
    mutating func addFolder(named name: String, color: TerminalFolderColor? = nil, on hostID: UUID) -> UUID {
        let folder = TerminalSidebarFolder(name: name, color: color)
        folderLists[hostID, default: []].append(folder)
        sessions[hostID, default: []].insert(Self.token(folder.id), at: 0)
        return folder.id
    }

    mutating func renameFolder(_ id: UUID, to name: String, on hostID: UUID) {
        guard let index = folderLists[hostID]?.firstIndex(where: { $0.id == id }) else { return }
        folderLists[hostID]?[index].name = name
    }

    mutating func colorFolder(_ id: UUID, _ color: TerminalFolderColor?, on hostID: UUID) {
        guard let index = folderLists[hostID]?.firstIndex(where: { $0.id == id }) else { return }
        folderLists[hostID]?[index].color = color
    }

    /// Removes a folder; its sessions go back to the host's ungrouped list.
    mutating func deleteFolder(_ id: UUID, on hostID: UUID) {
        folderLists[hostID]?.removeAll { $0.id == id }
        sessions[hostID]?.removeAll { $0 == Self.token(id) }
        membership[hostID] = membership[hostID]?.filter { $0.value != id }
        collapsedFolders.remove(id)
    }

    /// Puts a session in a folder, or back among the host's ungrouped sessions with `nil`.
    mutating func assign(_ session: TerminalSession, to folder: UUID?, on hostID: UUID) {
        if let folder, folderLists[hostID]?.contains(where: { $0.id == folder }) == true {
            membership[hostID, default: [:]][session.folderKey] = folder
        } else {
            membership[hostID]?.removeValue(forKey: session.folderKey)
        }
    }

    /// Forgets a session that was closed on purpose.
    mutating func forget(_ session: TerminalSession, on hostID: UUID) {
        membership[hostID]?.removeValue(forKey: session.folderKey)
    }

    // MARK: Favourites

    func isFavorite(_ session: TerminalSession, on hostID: UUID) -> Bool {
        favorites[hostID]?.contains(session.folderKey) == true
    }

    mutating func setFavorite(_ session: TerminalSession, _ favorite: Bool, on hostID: UUID) {
        var keys = favorites[hostID, default: []]
        keys.removeAll { $0 == session.folderKey }
        if favorite { keys.append(session.folderKey) }
        favorites[hostID] = keys
    }

    mutating func toggleCollapsed(_ folder: UUID) {
        if collapsedFolders.remove(folder) == nil { collapsedFolders.insert(folder) }
    }

    // MARK: Order

    /// The host's folders and sessions as one list, in saved order; new ones go last.
    func arrangement(of all: [TerminalSession], on hostID: UUID) -> [[String]] {
        let valid = Set(all.map(\.stableIdentity) + folders(on: hostID).map(\.token))
        var seen = Set<[String]>()
        var result = sessions[hostID, default: []].filter { valid.contains($0) && seen.insert($0).inserted }
        result += folders(on: hostID).map(\.token).filter { !seen.contains($0) }
        result += all.map(\.stableIdentity).filter { !seen.contains($0) }
        return result
    }

    mutating func setSessions(_ moved: [TerminalSession], within all: [TerminalSession], on hostID: UUID) {
        let movedIDs = moved.map(\.stableIdentity)
        let affected = Set(movedIDs)
        var arranged = movedIDs.makeIterator()
        sessions[hostID] = arrangement(of: all, on: hostID).map { token in
            affected.contains(token) ? arranged.next() ?? token : token
        }
    }

    /// Moves `item` next to `target` in the host's single order: after it when it came from before, else before it.
    mutating func place(_ item: [String], onto target: [String], within all: [TerminalSession], on hostID: UUID) {
        var order = arrangement(of: all, on: hostID)
        guard item != target, let from = order.firstIndex(of: item), let to = order.firstIndex(of: target) else { return }
        order.remove(at: from)
        // Removing the item shifted a later target up by one, so this index lands after it then and before it otherwise.
        order.insert(item, at: to)
        sessions[hostID] = order
    }

    /// Replaces the order of the items in `moved` (folders and sessions, as they are shown) within the host's order.
    mutating func setArrangement(_ moved: [[String]], within all: [TerminalSession], on hostID: UUID) {
        let affected = Set(moved)
        var arranged = moved.makeIterator()
        sessions[hostID] = arrangement(of: all, on: hostID).map { token in
            affected.contains(token) ? arranged.next() ?? token : token
        }
    }

    // MARK: Sharing through the host (see TerminalSidebarSync.swift)

    func folderList(on hostID: UUID) -> [TerminalSidebarFolder] { folderLists[hostID, default: []] }
    func membershipMap(on hostID: UUID) -> [String: UUID] { membership[hostID, default: [:]] }
    func sessionOrder(on hostID: UUID) -> [[String]] { sessions[hostID, default: []] }
    func favoriteKeys(on hostID: UUID) -> [String] { favorites[hostID, default: []] }
    func allFolderIDs(except hostID: UUID) -> Set<UUID> {
        Set(folderLists.filter { $0.key != hostID }.values.flatMap { $0.map(\.id) })
    }

    mutating func replaceArrangement(on hostID: UUID, folders: [TerminalSidebarFolder],
                                     membership newMembership: [String: UUID], order: [[String]], favorites newFavorites: [String]) {
        folderLists[hostID] = folders
        membership[hostID] = newMembership
        sessions[hostID] = order
        favorites[hostID] = newFavorites
    }

    /// Hosts whose folders from before sharing were already offered to the host.
    var migratedHosts: Set<UUID> = []

    mutating func removeDevice(_ hostID: UUID) {
        migratedHosts.remove(hostID)
        devices.removeAll { $0 == hostID }
        sessions.removeValue(forKey: hostID)
        collapsedFolders.subtract(folderLists[hostID, default: []].map(\.id))
        folderLists.removeValue(forKey: hostID)
        membership.removeValue(forKey: hostID)
        favorites.removeValue(forKey: hostID)
    }

    private func ordered<Item, ID: Hashable>(_ items: [Item], by ids: [ID], key: KeyPath<Item, ID>) -> [Item] {
        guard !ids.isEmpty else { return items }
        let rank = Dictionary(ids.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return items.enumerated().sorted { left, right in
            let leftRank = rank[left.element[keyPath: key]] ?? ids.count
            let rightRank = rank[right.element[keyPath: key]] ?? ids.count
            return leftRank == rightRank ? left.offset < right.offset : leftRank < rightRank
        }.map(\.element)
    }
}

#if os(macOS)
struct TerminalSidebarDrag<Payload: Encodable>: ViewModifier {
    let type: String
    let item: Payload
    let title: String
    let icon: String
    let tint: Color
    let enabled: Bool
    let lifted: () -> Void

    func body(content: Content) -> some View {
        if enabled { dragSource(content) }
        else { content }
    }

    private func dragSource(_ content: Content) -> some View {
        content.onDrag {
            lifted()
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .ownProcess) { handler in
                do { handler(try JSONEncoder().encode(item), nil) }
                catch { handler(nil, error) }
                return nil
            }
            return provider
        } preview: {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(TerminalChrome.chrome, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(TerminalChrome.accent.opacity(0.7))
                }
        }
    }
}

struct TerminalSidebarDrop<Payload: Decodable>: ViewModifier {
    let type: String
    let edge: VerticalEdge?
    let move: @MainActor (Payload) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .overlay(alignment: edge == .bottom ? .bottom : .top) {
                if targeted && edge != nil {
                    Capsule().fill(TerminalChrome.accent)
                        .frame(height: 2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [type], isTargeted: $targeted) { providers in
                guard edge != nil, let provider = providers.first else { return false }
                provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    guard let data, let source = try? JSONDecoder().decode(Payload.self, from: data) else { return }
                    Task { @MainActor in move(source) }
                }
                return true
            }
    }
}

struct TerminalSidebarFolderDrag: Codable {
    static let type = "app.hakobs.gitkittie.terminal.sidebar-folder"
    let hostID: UUID
    let folderID: UUID
}

struct TerminalSidebarSessionDrag: Codable {
    static let type = "app.hakobs.gitkittie.terminal.sidebar-session"
    static let deviceType = "app.hakobs.gitkittie.terminal.sidebar-device"
    let hostID: UUID
    let sessionID: [String]
}
#endif

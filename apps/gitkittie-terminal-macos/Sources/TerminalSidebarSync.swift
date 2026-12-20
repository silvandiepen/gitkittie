import Foundation

/// The sidebar arrangement a host shares with every device paired with it: folders, who is in them, and the order.
/// Collapsed state is not part of it; that stays on each device.
struct TerminalRemoteSidebar: Codable, Equatable {
    struct Folder: Codable, Equatable {
        var id: String
        var name: String
        var color: String?
    }

    var revision = 0
    var folders: [Folder] = []
    /// Session `folderKey` to the id of the folder holding it.
    var membership: [String: String] = [:]
    /// Folders (`["folder", id]`) and sessions (`stableIdentity`) in one list.
    var order: [[String]] = []
    /// Session `folderKey`s marked as favourites. Nil from a host older than favourites; such a host keeps none.
    var favorites: [String]?
    /// Whether this device may change the layout. Only sent by the host.
    var may_edit: Bool?
}

enum TerminalSidebarSaveResult {
    case saved(TerminalRemoteSidebar)
    /// Another device changed the layout first; this is what the host has now.
    case conflict(TerminalRemoteSidebar)
}

extension TerminalHTTP {
    static func saveSidebar(_ layout: TerminalRemoteSidebar, on host: TerminalHost) async throws -> TerminalSidebarSaveResult {
        struct Body: Encodable {
            let base_revision: Int
            let folders: [TerminalRemoteSidebar.Folder]
            let membership: [String: String]
            let order: [[String]]
            let favorites: [String]?
        }
        var request = try request(host.endpoint("sidebar-layout"), hostID: host.id)
        request.httpMethod = "PUT"
        request.httpBody = try JSONEncoder().encode(Body(base_revision: layout.revision, folders: layout.folders,
                                                         membership: layout.membership, order: layout.order,
                                                         favorites: layout.favorites))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await load(request, on: host)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: return .saved(try JSONDecoder().decode(TerminalRemoteSidebar.self, from: data))
        case 409: return .conflict(try JSONDecoder().decode(TerminalRemoteSidebar.self, from: data))
        default:
            if (400..<500).contains(status), let text = String(data: data, encoding: .utf8), !text.isEmpty, text.count < 300 {
                throw TerminalHostError.detail(text)
            }
            throw TerminalHostError.http(status)
        }
    }
}

extension TerminalSidebarOrder {
    /// This device's arrangement for a host, in the host's format.
    func remoteLayout(on hostID: UUID) -> TerminalRemoteSidebar {
        let folders = folderList(on: hostID)
        let ids = Set(folders.map(\.id))
        return TerminalRemoteSidebar(
            folders: folders.map { .init(id: $0.id.uuidString, name: $0.name, color: $0.color?.rawValue) },
            membership: membershipMap(on: hostID).filter { ids.contains($0.value) }.mapValues(\.uuidString),
            order: sessionOrder(on: hostID),
            favorites: favoriteKeys(on: hostID))
    }

    /// Replaces this device's arrangement for a host with the host's. Collapsed state is kept.
    mutating func adopt(_ remote: TerminalRemoteSidebar, on hostID: UUID) {
        let folders = remote.folders.compactMap { folder -> TerminalSidebarFolder? in
            guard let id = UUID(uuidString: folder.id) else { return nil }
            return TerminalSidebarFolder(id: id, name: folder.name, color: folder.color.flatMap(TerminalFolderColor.init(rawValue:)))
        }
        let ids = Set(folders.map(\.id))
        replaceArrangement(on: hostID, folders: folders,
                           membership: remote.membership.compactMapValues { UUID(uuidString: $0) }.filter { ids.contains($0.value) },
                           order: remote.order,
                           // A host older than favourites keeps none: this device's own stay.
                           favorites: remote.favorites ?? favoriteKeys(on: hostID))
        collapsedFolders.formIntersection(ids.union(allFolderIDs(except: hostID)))
    }

    /// Adds what an older, device-only arrangement had to the host's, without duplicating a folder that is already
    /// there under the same name with the same sessions. Safe to apply twice.
    mutating func merge(legacy: TerminalRemoteSidebar, on hostID: UUID) {
        var current = remoteLayout(on: hostID)
        func members(_ layout: TerminalRemoteSidebar, of folder: String) -> Set<String> {
            Set(layout.membership.filter { $0.value == folder }.keys)
        }
        var renamed: [String: String] = [:]
        for folder in legacy.folders {
            let inside = members(legacy, of: folder.id)
            if let same = current.folders.first(where: {
                $0.name.caseInsensitiveCompare(folder.name) == .orderedSame && members(current, of: $0.id) == inside
            }) {
                renamed[folder.id] = same.id
                continue
            }
            current.folders.append(folder)
            current.order.insert(["folder", folder.id], at: 0)
            renamed[folder.id] = folder.id
        }
        for (key, folder) in legacy.membership where current.membership[key] == nil {
            if let target = renamed[folder] { current.membership[key] = target }
        }
        // Favourites made on this device join the host's.
        var favorites = current.favorites ?? []
        favorites += (legacy.favorites ?? []).filter { !favorites.contains($0) }
        current.favorites = favorites
        let known = Set(current.order)
        current.order += legacy.order.filter { token in
            !known.contains(token) && (token.first != "folder" || renamed[token.last ?? ""] != nil)
        }
        adopt(current, on: hostID)
    }
}

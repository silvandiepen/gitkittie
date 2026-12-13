import Foundation
import SwiftUI

struct TerminalSidebarOrder: Codable {
    var devices: [UUID] = []
    private var sessions: [UUID: [[String]]] = [:]

    func orderedDevices(_ hosts: [TerminalHost]) -> [TerminalHost] {
        ordered(hosts, by: devices, key: \.id)
    }

    func orderedSessions(_ items: [TerminalSession], on hostID: UUID) -> [TerminalSession] {
        ordered(items, by: sessions[hostID, default: []], key: \.stableIdentity)
    }

    mutating func setSessions(_ moved: [TerminalSession], within all: [TerminalSession], on hostID: UUID) {
        let movedIDs = moved.map(\.stableIdentity)
        let affected = Set(movedIDs)
        var arranged = movedIDs.makeIterator()
        sessions[hostID] = all.map { session in
            let id = session.stableIdentity
            return affected.contains(id) ? arranged.next() ?? id : id
        }
    }

    mutating func removeDevice(_ hostID: UUID) {
        devices.removeAll { $0 == hostID }
        sessions.removeValue(forKey: hostID)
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

struct TerminalSidebarSessionDrag: Codable {
    static let type = "app.hakobs.gitkittie.terminal.sidebar-session"
    static let deviceType = "app.hakobs.gitkittie.terminal.sidebar-device"
    let hostID: UUID
    let sessionID: [String]
}
#endif

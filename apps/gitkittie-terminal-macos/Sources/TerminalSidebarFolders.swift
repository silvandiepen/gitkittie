import SwiftUI

/// What the sessions inside a folder add up to, shown on the folder's row so a collapsed folder still says when
/// something in it needs you.
enum TerminalFolderRollup: Equatable {
    case none
    /// At least one session is working and none needs input.
    case working
    /// At least one session needs approval, input or attention.
    case attention

    var label: String? {
        switch self {
        case .none: nil
        case .working: "Working"
        case .attention: "Needs attention"
        }
    }

    /// `states` holds, per session, whether it needs approval and its agent state (nil when not an agent session).
    static func of(_ states: [(needsApproval: Bool, state: TerminalAgentState?)]) -> TerminalFolderRollup {
        if states.contains(where: { $0.needsApproval || $0.state == .waitingForInput || $0.state == .needsAttention }) {
            return .attention
        }
        return states.contains { $0.state == .running } ? .working : .none
    }
}

/// The contents of a folder's row: disclosure arrow, folder icon in its colour, name, roll-up and session count.
struct TerminalFolderLabel: View {
    let folder: TerminalSidebarFolder
    let count: Int
    let rollup: TerminalFolderRollup
    let collapsed: Bool

    var tint: Color { folder.color?.color ?? .secondary }

    #if os(macOS)
    private static let spacing: CGFloat = TerminalSidebarMetrics.gap
    #else
    private static let spacing: CGFloat = 8
    #endif

    private var disclosure: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
            .rotationEffect(.degrees(collapsed ? -90 : 0))
            #if os(macOS)
            .frame(width: TerminalSidebarMetrics.chevron)
            #else
            .frame(width: 10)
            #endif
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            disclosure
            Image(systemName: collapsed ? "folder.fill" : "folder")
                .foregroundStyle(tint)
                #if os(macOS)
                .frame(width: TerminalSidebarMetrics.icon, height: TerminalSidebarMetrics.icon)
                #else
                .frame(width: 20)
                #endif
            Text(folder.name).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            switch rollup {
            case .none: EmptyView()
            case .working: TerminalRowSpinner().accessibilityLabel("Working")
            case .attention:
                Circle().fill(.orange).frame(width: 8, height: 8).accessibilityLabel("Needs attention")
            }
            Text(count.formatted())
                .font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                .padding(.horizontal, 7).padding(.vertical, 1)
                .background(.primary.opacity(0.08), in: Capsule())
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(folder.name)
        .accessibilityValue([count == 1 ? "1 session" : "\(count) sessions", rollup.label,
                             collapsed ? "Collapsed" : "Expanded"].compactMap { $0 }.joined(separator: " · "))
        .accessibilityAddTraits([.isButton, .isHeader])
    }
}

/// The folder menu: rename, colour, delete. Shared by the folder's row and its actions button.
struct TerminalFolderMenu: View {
    let folder: TerminalSidebarFolder
    let rename: () -> Void
    let recolor: (TerminalFolderColor?) -> Void
    let delete: () -> Void

    var body: some View {
        Button("Rename Folder…", systemImage: "pencil", action: rename)
        Menu("Colour", systemImage: "paintpalette") {
            Button { recolor(nil) } label: {
                Label("None", systemImage: folder.color == nil ? "checkmark" : "circle.slash")
            }
            ForEach(TerminalFolderColor.allCases, id: \.self) { color in
                Button { recolor(color) } label: {
                    Label(color.label, systemImage: folder.color == color ? "checkmark" : "circle.fill")
                }
                .tint(color.color)
            }
        }
        Divider()
        Button("Delete Folder", systemImage: "trash", role: .destructive, action: delete)
    }
}

/// Names a new folder or renames one. For a new folder made from a session's menu, `moving` names that session.
struct TerminalFolderEdit: Identifiable {
    let id = UUID()
    let hostID: UUID
    /// The folder being renamed; nil when making a new one.
    var folder: UUID?
    var name = ""
    /// The session that goes into the new folder once it exists.
    var moving: TerminalSession?
}

struct TerminalFolderNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let edit: TerminalFolderEdit
    /// The host stores the folders for every paired device. False on an older host, where they stay on this device.
    let shared: Bool
    let save: (String) -> Void
    @State private var name: String
    @FocusState private var focused: Bool

    init(edit: TerminalFolderEdit, shared: Bool, save: @escaping (String) -> Void) {
        self.edit = edit
        self.shared = shared
        self.save = save
        _name = State(initialValue: edit.name)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        TerminalSheet(title: edit.folder == nil ? "New Folder" : "Rename Folder") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Folder name").font(.subheadline.weight(.semibold))
                TextField("Folder name", text: $name)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .focused($focused)
                    .onSubmit(commit)
                Text(shared ? "Folders group sessions under this host in the sidebar, on every device paired with it."
                     : "Folders group sessions under this host in the sidebar, on this device only. Update Terminal on the host to share them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } secondary: {
            Button("Cancel") { dismiss() }
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
        } primary: {
            Button(edit.folder == nil ? "Create" : "Save", action: commit)
                .disabled(trimmed.isEmpty)
                #if os(macOS)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                #endif
        }
        #if os(macOS)
        .frame(width: 420, height: 230)
        #endif
        .onAppear { focused = true }
    }

    private func commit() {
        guard !trimmed.isEmpty else { return }
        save(trimmed)
        dismiss()
    }
}

#if os(macOS)
/// A folder's row as a drop target: a session dropped on it moves into the folder; a folder dropped on it takes its place.
struct TerminalFolderDrop: ViewModifier {
    let tint: Color
    /// Where a dragged folder would land relative to this one, or nil when no folder is being dragged over it.
    let folderEdge: VerticalEdge?
    let moveSession: @MainActor (TerminalSidebarSessionDrag) -> Void
    let moveFolder: @MainActor (TerminalSidebarFolderDrag) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if targeted && folderEdge == nil {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(tint, lineWidth: 1.5)
                        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: folderEdge == .bottom ? .bottom : .top) {
                if targeted, folderEdge != nil {
                    Capsule().fill(TerminalChrome.accent).frame(height: 2).allowsHitTesting(false)
                }
            }
            .onDrop(of: [TerminalSidebarSessionDrag.type, TerminalSidebarFolderDrag.type], isTargeted: $targeted) { providers in
                guard let provider = providers.first else { return false }
                if provider.hasItemConformingToTypeIdentifier(TerminalSidebarFolderDrag.type) {
                    guard folderEdge != nil else { return false }
                    provider.loadDataRepresentation(forTypeIdentifier: TerminalSidebarFolderDrag.type) { data, _ in
                        guard let data, let source = try? JSONDecoder().decode(TerminalSidebarFolderDrag.self, from: data) else { return }
                        Task { @MainActor in moveFolder(source) }
                    }
                    return true
                }
                provider.loadDataRepresentation(forTypeIdentifier: TerminalSidebarSessionDrag.type) { data, _ in
                    guard let data, let source = try? JSONDecoder().decode(TerminalSidebarSessionDrag.self, from: data) else { return }
                    Task { @MainActor in moveSession(source) }
                }
                return true
            }
    }
}

/// A host's row as a drop target for sessions: dropping one there takes it out of its folder.
struct TerminalHostSessionDrop: ViewModifier {
    let move: @MainActor (TerminalSidebarSessionDrag) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(TerminalChrome.accent, lineWidth: 1.5).allowsHitTesting(false)
                }
            }
            .onDrop(of: [TerminalSidebarSessionDrag.type], isTargeted: $targeted) { providers in
                guard let provider = providers.first else { return false }
                provider.loadDataRepresentation(forTypeIdentifier: TerminalSidebarSessionDrag.type) { data, _ in
                    guard let data, let source = try? JSONDecoder().decode(TerminalSidebarSessionDrag.self, from: data) else { return }
                    Task { @MainActor in move(source) }
                }
                return true
            }
    }
}
#endif

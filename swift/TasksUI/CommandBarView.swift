import GitKanbanKit
import GitKittieKit
import SwiftUI

/// ⌘K (GKT-017): one field for tasks of every loaded board and for commands. Up and down
/// choose, Return runs, Escape closes. Recent choices come first while the field is empty.
struct CommandBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppearancePreference.key) private var appearance = AppearancePreference.defaultValue
    @State private var query = ""
    @State private var selection: String?
    @FocusState private var focused: Bool
    /// The store's full-text hits for `storeQuery`; the in-memory matcher answers until they
    /// are in, and when the store has nothing yet.
    @State private var store: CommandSearchProvider?
    @State private var storeQuery = ""

    private var items: [CommandBarItem] {
        model.commandBarItems(query, search: storeQuery == query ? store : nil, recents: CommandBarRecents().ids)
    }

    var body: some View {
        let rows = items
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search tasks, or type a command", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { if let row = current(rows) { run(row) } }
                    .accessibilityIdentifier("commandBarField")
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
            }
            .padding(14)
            Divider()
            if rows.isEmpty {
                Text(query.isEmpty ? "Nothing to show yet." : "No task or command matches “\(query)”.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(rows) { row in
                                CommandBarRow(item: row, isSelected: row.id == (selection ?? rows.first?.id))
                                    .id(row.id)
                                    .onTapGesture { run(row) }
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: selection) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
        }
        .frame(maxWidth: 640, maxHeight: 480)
        #if os(macOS)
        .frame(minWidth: 560)
        #endif
        .background(Theme.panel)
        .onAppear { focused = true }
        .task(id: query) {
            let asked = query
            let found = await model.storeSearchProvider(asked)
            guard !Task.isCancelled else { return }
            store = found
            storeQuery = asked
        }
        .onChange(of: query) { _, _ in selection = nil }
        .onKeyPress(.downArrow) { move(1, rows); return .handled }
        .onKeyPress(.upArrow) { move(-1, rows); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
        .accessibilityIdentifier("commandBar")
    }

    private func current(_ rows: [CommandBarItem]) -> CommandBarItem? {
        rows.first { $0.id == selection } ?? rows.first
    }

    private func move(_ step: Int, _ rows: [CommandBarItem]) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == (selection ?? rows[0].id) } ?? 0
        selection = rows[min(max(index + step, 0), rows.count - 1)].id
    }

    private func run(_ item: CommandBarItem) {
        CommandBarRecents().record(item.id)
        dismiss()
        Task {
            if await model.runCommandBar(item) == false {
                // The theme is the app's, not the board's.
                appearance = AppearancePreference.toggled(appearance)
            }
        }
    }
}

private struct CommandBarRow: View {
    let item: CommandBarItem
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol).frame(width: 22).foregroundStyle(isSelected ? .white : Theme.accentText)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).lineLimit(1).foregroundStyle(isSelected ? .white : .primary)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.caption).lineLimit(1)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(isSelected ? Theme.accentFill : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

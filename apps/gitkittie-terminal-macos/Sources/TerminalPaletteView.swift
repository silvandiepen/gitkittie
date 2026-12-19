import SwiftUI

/// The command palette: a search field over a ranked list. The Mac shows it as a floating panel, iOS and iPadOS in a sheet
/// (see `TerminalPalettePanel`); both are this view.
struct TerminalPaletteView: View {
    /// The browser's commands: sessions, new sessions, host actions and what applies to the open session from outside its pane.
    let browserCommands: [PaletteCommand]
    let registry: TerminalPaletteRegistry
    let recents: [String]
    let run: (PaletteCommand) -> Void
    let close: () -> Void

    @State private var query = ""
    @State private var selected: String?
    @FocusState private var searching: Bool

    private var results: [PaletteCommand] {
        PaletteMatcher.rank(query: query, commands: registry.sessionCommands + browserCommands, recents: recents)
    }

    var body: some View {
        let results = results
        VStack(spacing: 0) {
            searchField
            Divider()
            if results.isEmpty {
                Text(query.isEmpty ? "Nothing to run yet." : "No commands match “\(query)”.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
                    .accessibilityAddTraits(.updatesFrequently)
            } else {
                list(results)
            }
        }
        .onAppear { searching = true; selected = results.first?.id }
        .onChange(of: query) { _, _ in
            let fresh = self.results
            selected = fresh.first?.id
            AccessibilityNotification.Announcement(fresh.isEmpty ? "No results" : "\(fresh.count) results").post()
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search sessions and commands", text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($searching)
                .autocorrectionDisabledCompat()
                .onSubmit { runSelected() }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.escape) { close(); return .handled }
                .accessibilityLabel("Search commands")
                .accessibilityHint("Type to filter. Use the up and down arrows to choose, Return to run.")
                .accessibilityIdentifier("terminal-palette-search")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
    }

    private func list(_ results: [PaletteCommand]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(results) { command in
                        row(command, isSelected: command.id == selected)
                            .id(command.id)
                    }
                }
                .padding(8)
            }
            .onChange(of: selected) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func row(_ command: PaletteCommand, isSelected: Bool) -> some View {
        Button { run(command) } label: {
            HStack(spacing: 12) {
                Image(systemName: command.icon)
                    .font(.body)
                    .frame(width: 24)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(command.title).font(.body).lineLimit(1)
                    if let subtitle = command.subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if let shortcut = command.shortcut {
                    Text(shortcut).font(.callout).foregroundStyle(.secondary).monospaced()
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(command.title)
        .accessibilityValue(accessibilityValue(of: command))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func accessibilityValue(of command: PaletteCommand) -> String {
        [command.subtitle, command.shortcut.map { "Shortcut \($0)" }].compactMap { $0 }.joined(separator: ", ")
    }

    private func move(_ step: Int) {
        let ids = results.map(\.id)
        guard !ids.isEmpty else { return }
        let current = selected.flatMap { ids.firstIndex(of: $0) } ?? (step > 0 ? -1 : 0)
        selected = ids[min(max(current + step, 0), ids.count - 1)]
    }

    private func runSelected() {
        let results = results
        if let command = results.first(where: { $0.id == selected }) ?? results.first { run(command) }
    }
}

private extension View {
    @ViewBuilder func autocorrectionDisabledCompat() -> some View {
        #if os(iOS)
        autocorrectionDisabled().textInputAutocapitalization(.never)
        #else
        autocorrectionDisabled()
        #endif
    }
}

#if os(macOS)
/// The Mac's palette: a panel floating over the window, centred, over a dimmed backdrop. Clicking outside or Escape closes it.
struct TerminalPaletteOverlay: View {
    let browserCommands: [PaletteCommand]
    let registry: TerminalPaletteRegistry
    let recents: [String]
    let run: (PaletteCommand) -> Void
    let close: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
            TerminalPaletteView(browserCommands: browserCommands, registry: registry, recents: recents,
                                run: run, close: close)
                .frame(width: 600, height: 420)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .background(TerminalChrome.chrome.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(TerminalChrome.line, lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 28, y: 12)
                .padding(.bottom, 60)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Command palette")
                .accessibilityAddTraits(.isModal)
        }
    }
}
#else
/// The palette on iPhone and iPad: a sheet, so the keyboard and Dynamic Type behave as in any other sheet.
struct TerminalPaletteSheet: View {
    let browserCommands: [PaletteCommand]
    let registry: TerminalPaletteRegistry
    let recents: [String]
    let run: (PaletteCommand) -> Void
    let close: () -> Void

    var body: some View {
        NavigationStack {
            TerminalPaletteView(browserCommands: browserCommands, registry: registry, recents: recents,
                                run: run, close: close)
                .background(MobileTerminalTheme.background)
                .navigationTitle("Command Palette")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
                }
        }
        .tint(MobileTerminalTheme.accent)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
#endif

/// Presents the palette over the browser: a floating panel on the Mac, a sheet on iOS (with Cmd-K for a hardware keyboard,
/// which the Mac gets from the Sessions menu), and lets the session pane's menu open it. A modifier, so the browser's
/// body stays small enough to type-check.
struct TerminalPalettePresenter: ViewModifier {
    @Binding var showing: Bool
    /// iOS: what to run once the sheet has gone, so a sheet a command opens is not presented over it.
    @Binding var afterDismiss: (() -> Void)?
    let registry: TerminalPaletteRegistry
    let recents: [String]
    let commands: () -> [PaletteCommand]
    let run: (PaletteCommand) -> Void
    let toggle: () -> Void

    func body(content: Content) -> some View {
        let base = content
            .environment(registry)
            .onAppear { registry.open = toggle }
        #if os(macOS)
        base.overlay {
            if showing {
                TerminalPaletteOverlay(browserCommands: commands(), registry: registry, recents: recents,
                                       run: run) { showing = false }
            }
        }
        #else
        base
            .sheet(isPresented: $showing, onDismiss: {
                let next = afterDismiss
                afterDismiss = nil
                next?()
            }) {
                TerminalPaletteSheet(browserCommands: commands(), registry: registry, recents: recents,
                                     run: run) { showing = false }
            }
            .background {
                // Kept in the tree, not hidden, so the shortcut works.
                Button("Command Palette", action: toggle)
                    .keyboardShortcut("k", modifiers: .command)
                    .opacity(0).frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        #endif
    }
}

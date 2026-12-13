import SwiftUI
import GitKanbanKit

@main
struct GitKanbanApp: App {
    /// Owns the model, and takes the images dropped on the Dock icon (`AppDelegate.swift`).
    @NSApplicationDelegateAdaptor(TasksAppDelegate.self) private var appDelegate
    private var model: AppModel { appDelegate.model }
    @AppStorage(AppearancePreference.key) private var appearance = AppearancePreference.defaultValue
    private var scheme: ColorScheme { CaptureHooks.colorScheme ?? (appearance == "light" ? .light : .dark) }

    init() {
        // Thin overlay scrollbars that only show while scrolling, whatever System Settings says
        // (the wide "Always" ones draw a light track across the dark window). This app's own
        // preference: it changes nothing for other apps.
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
    }

    var body: some Scene {
        WindowGroup(id: TasksAppDelegate.mainWindowID) {
            RootView()
                .boardTransfer()
                .environment(model)
                .modifier(RegistersMainWindowOpener(delegate: appDelegate))
                .frame(minWidth: 900, minHeight: 600)
                .background(SolidWindow())
                .modifier(TerminalWindowChrome())
                .boardAccent(model, scheme: scheme)
                .preferredColorScheme(scheme)
                .onAppear { CaptureHooks.applyWindowSize() }
                .task {
                    // Test hook: launch with GITKANBAN_DEMO=1 to open the offline demo.
                    if CaptureHooks.isDemo {
                        await model.loadDemo()
                        // `GITKANBAN_OPEN=settings|docs` — open that screen of the demo, for screenshots.
                        switch ProcessInfo.processInfo.environment["GITKANBAN_OPEN"] {
                        case "settings": model.wantsProjectSettings = true
                        case "docs":
                            if !model.hasDocs { _ = await model.createDoc(title: "Camera rules") }
                            model.isShowingDocs = true
                        default: break
                        }
                    } else {
                        await model.restore()
                        // `GITKANBAN_OPEN=docs` — start on the open board's Docs, for screenshots.
                        // `GITKANBAN_BOARD=<name>` — start on that board, for screenshots.
                        if let wanted = ProcessInfo.processInfo.environment["GITKANBAN_BOARD"] {
                            for repo in model.addedRepos {
                                if let board = repo.boards.first(where: { $0.name == wanted || $0.folder.hasSuffix(wanted) }) {
                                    await model.openBoard(repo, folder: board.folder)
                                    break
                                }
                            }
                        }
                        if ProcessInfo.processInfo.environment["GITKANBAN_OPEN"] == "docs" { model.isShowingDocs = true }
                        // `GITKANBAN_OPEN=all` — start on All Tasks; `GITKANBAN_CARD=<id>` — with that task selected;
                        // `GITKANBAN_VIEW=list|calendar` — in that view. For screenshots.
                        if ProcessInfo.processInfo.environment["GITKANBAN_OPEN"] == "all" { model.isShowingAllTasks = true }
                        if let id = ProcessInfo.processInfo.environment["GITKANBAN_CARD"] { model.selectedCard = model.card(withID: id) }
                        if let view = ProcessInfo.processInfo.environment["GITKANBAN_VIEW"].flatMap(BoardViewMode.init(rawValue:)) { model.boardViewMode = view }
                        // Agents on this Mac reach the boards through the app (Agent Access).
                        await model.startAgentServerIfEnabled()
                        await model.startNotifications()
                    }
                }
        }
        // Files and links opened in Tasks (an image dropped on the Dock icon, Open With, a
        // gitkittie-tasks:// link) go to the app delegate, which shows them in the window that
        // is open. Without this SwiftUI also opens a new window for each (GITKITTIE-196).
        .handlesExternalEvents(matching: [])
        // No `.disabled(…)` on these items: a command reads the model once, when the menu is
        // built at launch — before `restore()` has loaded the sidebar and the board — and does
        // not follow the model after that. Disabled then, ⌘N, ⌘R and ⌘F stayed disabled for
        // good (GITKITTIE-097). Each action checks the model itself when it runs.
        .commands {
            // ⌘N is a new task — on the open board, or on the board you pick — not a window.
            CommandGroup(replacing: .newItem) {
                Button("New Task…") { model.requestNewTask() }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .importExport) {
                Button("Export Board as JSON…") { model.transferRequest = .exportOpenBoard }
                Button("Export All Boards as JSON…") { model.transferRequest = .exportAll }
                Button("Import from JSON…") { model.transferRequest = .importFile }
            }
            CommandGroup(after: .toolbar) {
                Button("Refresh Board") {
                    Task {
                        // On Reviews it looks for new review requests (GITKITTIE-196).
                        if model.isShowingReviews { await model.loadReviewInbox(); return }
                        if let repo = model.activeRepo, let folder = model.activeBoardFolder {
                            await model.openBoard(repo, folder: folder)
                        }
                    }
                }
                .keyboardShortcut("r")

                Button("Find…") { if model.board != nil { model.isShowingSearch = true } }
                    .keyboardShortcut("f")
                Button("Command Bar…") { model.isShowingCommandBar = true }
                    .keyboardShortcut("k")
                Button("Toggle Theme") { appearance = AppearancePreference.toggled(appearance) }
            }
            // Cards and boards from the keyboard (GKT-017). Each action checks the model itself.
            CommandMenu("Card") {
                Button("Move to Next Lane") { Task { await model.moveSelectedCard(.forward) } }
                    .keyboardShortcut("]")
                Button("Move to Previous Lane") { Task { await model.moveSelectedCard(.back) } }
                    .keyboardShortcut("[")
                Button("Move to Done") { Task { await model.moveSelectedCardToDone() } }
                    .keyboardShortcut(.return, modifiers: .command)
            }
            CommandMenu("Boards") {
                Button("Home") { model.showAllTasksHome() }
                    .keyboardShortcut("0")
                Divider()
                ForEach(1...9, id: \.self) { number in
                    Button("Board \(number)") { Task { await model.openBoardShortcut(number) } }
                        .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .control)
                }
            }
        }

        // A task in a window of its own: double-click on the board, or Open in Panel.
        WindowGroup("Task", id: TaskPanel.windowID, for: String.self) { $cardID in
            if let cardID {
                TaskPanel(cardID: cardID)
                    .environment(model)
                    .background(SolidWindow())
                    .tint(Theme.accent)
                    .preferredColorScheme(scheme)
            }
        }
        .defaultSize(width: 920, height: 760)
        .handlesExternalEvents(matching: [])

        // Check in Browser (GITKITTIE-135): a check's page at the exact size of each of its
        // sizes, its checklist beside it. The window takes its content's size, so choosing
        // another size resizes it.
        WindowGroup("Check in Browser", id: CheckWindowValue.windowID, for: CheckWindowValue.self) { $value in
            if let value {
                CheckWindowView(value: value)
                    .environment(model)
                    .background(SolidWindow())
                    .tint(Theme.accent)
                    .preferredColorScheme(scheme)
            }
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])
    }
}

/// Launch hooks that let `@sil/app-release` drive the app for App Store screenshots
/// (see `release/macos.json`). A capture has to be reproducible: same data, same
/// appearance, same size. Every hook is a no-op when its variable is unset, so a normal
/// launch behaves exactly as before.
enum CaptureHooks {
    private static let environment = ProcessInfo.processInfo.environment

    /// `GITKANBAN_DEMO=1` — load the offline demo board instead of restoring a session.
    static var isDemo: Bool { environment["GITKANBAN_DEMO"] == "1" }

    /// `GITKANBAN_APPEARANCE=light|dark` — pin the appearance so both variants are
    /// reproducible rather than following the system setting.
    static var colorScheme: ColorScheme? {
        switch environment["GITKANBAN_APPEARANCE"] {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    /// `GITKANBAN_WINDOW_SIZE=<width>x<height>` — App Store screenshots must land on one
    /// of Apple's fixed dimensions, and the window is otherwise free-floating.
    ///
    /// This resizes the `NSWindow` rather than constraining the root view: a fixed
    /// `.frame` on the content leaves SwiftUI unable to size the window at all when there
    /// is no remembered frame, and the window then never appears.
    @MainActor
    static func applyWindowSize() {
        guard let raw = environment["GITKANBAN_WINDOW_SIZE"] else { return }
        let parts = raw.split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2, parts.allSatisfy({ $0 > 0 }) else { return }
        let size = CGSize(width: parts[0], height: parts[1])
        DispatchQueue.main.async {
            guard let window = NSApplication.shared.windows.first(where: { $0.isVisible }) else { return }
            window.setContentSize(size)
            window.center()
        }
    }
}

/// Gives the window the app's own opaque background, in place of the system's translucent
/// one that takes a tint from the desktop picture, and keeps the whole app (sheets and
/// menus too) in the dark appearance the design is drawn in.
struct SolidWindow: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.backgroundColor = NSColor(Theme.window)
            window.isOpaque = true
            apply()
        }
        func apply() {
            let light = UserDefaults.standard.string(forKey: AppearancePreference.key) == "light"
            if CaptureHooks.colorScheme == nil { NSApplication.shared.appearance = NSAppearance(named: light ? .aqua : .darkAqua) }
            window?.backgroundColor = NSColor(Theme.window)
        }
    }
    @AppStorage(AppearancePreference.key) private var appearance = AppearancePreference.defaultValue
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) { _ = appearance; nsView.apply() }
}

/// Small AppKit helpers so the ported views can copy/open/save on macOS.
enum Platform {
    static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
    static func open(_ url: URL) { NSWorkspace.shared.open(url) }

    /// Present a save panel to write `data` to a user-chosen location.
    @MainActor static func save(data: Data, suggestedName: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
        }
    }
}

/// The window top as Terminal draws it: no toolbar band, the window's own surface behind the floating sidebar
/// and the title row. `containerBackground` needs macOS 15; before it the toolbar takes the window colour.
private struct TerminalWindowChrome: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content
                .containerBackground(Theme.window, for: .window)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content.toolbarBackground(Theme.window, for: .windowToolbar)
        }
    }
}

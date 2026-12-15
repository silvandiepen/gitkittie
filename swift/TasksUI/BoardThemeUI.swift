import GitKanbanKit
import GitKittieKit
import SwiftUI

extension Color {
    init(hex: String) {
        let c = BoardTheme.rgb(hex)
        self.init(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
    }
}

extension AppModel {
    /// "repoID|folder" of the board on screen.
    var activeBoardKey: String? {
        guard let repo = activeRepo, let folder = activeBoardFolder else { return nil }
        return "\(repo.id)|\(folder)"
    }

    /// The theme of the board on screen (saved on this device, else from its README colour).
    func activeBoardTheme() -> BoardTheme? {
        guard let key = activeBoardKey else { return nil }
        let color = activeRepo?.boards.first { $0.folder == activeBoardFolder }?.color
        return BoardThemeStore().effective(for: key, colorName: color)
    }
}

/// The window's own surface washed with the board's colours. A change of board cross-fades
/// (not with Reduce Motion), and nothing is added under Increase Contrast.
struct BoardThemeBackdrop: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var revision = 0

    var body: some View {
        let key = model.activeBoardKey ?? ""
        ZStack {
            Theme.window
            if contrast != .increased, let theme = model.activeBoardTheme() {
                wash(theme)
                    .id("\(key)#\(revision)")
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: key)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: revision)
        .ignoresSafeArea()
        .onReceive(NotificationCenter.default.publisher(for: .boardThemeChanged)) { _ in revision += 1 }
        .accessibilityHidden(true)
    }

    private func wash(_ theme: BoardTheme) -> some View {
        let amount = BoardTheme.washAmount(dark: scheme == .dark, increasedContrast: false)
        let colors = theme.colors.map { Color(hex: $0).opacity(amount) }
        return ZStack {
            LinearGradient(colors: colors.count > 1 ? colors : [colors[0], colors[0].opacity(amount * 0.4)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if theme.grain { GrainOverlay().opacity(scheme == .dark ? 0.07 : 0.05).blendMode(scheme == .dark ? .screen : .multiply) }
        }
    }
}

/// Fine noise, drawn once.
private struct GrainOverlay: View {
    var body: some View {
        Canvas { context, size in
            var generator = SeededGenerator(seed: 7)
            let dots = Int(size.width * size.height / 90)
            for _ in 0..<min(dots, 12000) {
                let x = Double.random(in: 0..<size.width, using: &generator), y = Double.random(in: 0..<size.height, using: &generator)
                context.fill(Path(CGRect(x: x, y: y, width: 1, height: 1)), with: .color(.white))
            }
        }
        .allowsHitTesting(false)
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 29)
    }
}

extension View {
    /// Tints controls with the open board's accent, moved until it reads at 4.5:1 on the window.
    func boardAccent(_ model: AppModel, scheme: ColorScheme) -> some View {
        modifier(BoardAccentModifier(model: model, scheme: scheme))
    }
}

private struct BoardAccentModifier: ViewModifier {
    let model: AppModel
    let scheme: ColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if contrast != .increased, let theme = model.activeBoardTheme(), theme != BoardTheme.fromColorName(nil) {
            let dark = scheme == .dark
            content.tint(Color(hex: theme.accent(on: dark ? "0B101B" : "F3F5F9", dark: dark)))
        } else {
            content.tint(Theme.accent)
        }
    }
}

/// Picks a board's theme: a preset, or one to three colours of your own, a sidebar tint and
/// grain. Saved on this device.
struct BoardThemeEditor: View {
    let boardKey: String
    let colorName: String?
    @State private var theme: BoardTheme

    init(boardKey: String, colorName: String?) {
        self.boardKey = boardKey
        self.colorName = colorName
        _theme = State(initialValue: BoardThemeStore().effective(for: boardKey, colorName: colorName))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Board colours").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(BoardTheme.presets, id: \.name) { preset in
                        Button { apply(preset.theme) } label: {
                            VStack(spacing: 4) {
                                HStack(spacing: 0) { ForEach(preset.theme.colors, id: \.self) { Color(hex: $0) } }
                                    .frame(width: 54, height: 26).clipShape(RoundedRectangle(cornerRadius: 6))
                                Text(preset.name).font(.caption2)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(preset.name) colours")
                    }
                }
            }
            HStack {
                ForEach(theme.colors.indices, id: \.self) { index in
                    ColorPicker("Colour \(index + 1)", selection: binding(index), supportsOpacity: false).labelsHidden()
                }
                if theme.colors.count < 3 {
                    Button { var next = theme; next.colors.append(theme.colors.last ?? BoardTheme.fallback); apply(next) } label: { Image(systemName: "plus.circle") }
                        .accessibilityLabel("Add a colour")
                }
                if theme.colors.count > 1 {
                    Button { var next = theme; next.colors.removeLast(); apply(next) } label: { Image(systemName: "minus.circle") }
                        .accessibilityLabel("Remove a colour")
                }
            }
            .buttonStyle(.borderless)
            Picker("Sidebar", selection: Binding(get: { theme.sidebar }, set: { var next = theme; next.sidebar = $0; apply(next) })) {
                Text("Dark").tag(BoardTheme.SidebarTint.dark)
                Text("Light").tag(BoardTheme.SidebarTint.light)
            }
            .pickerStyle(.segmented)
            Toggle("Grain", isOn: Binding(get: { theme.grain }, set: { var next = theme; next.grain = $0; apply(next) }))
            Button("Use the board's colour") {
                BoardThemeStore().save(nil, for: boardKey)
                theme = .fromColorName(colorName)
                NotificationCenter.default.post(name: .boardThemeChanged, object: nil)
            }
        }
    }

    private func binding(_ index: Int) -> Binding<Color> {
        Binding(
            get: { Color(hex: theme.colors[index]) },
            set: { color in
                var next = theme
                if let hex = color.hexString { next.colors[index] = hex }
                apply(next)
            }
        )
    }

    private func apply(_ next: BoardTheme) {
        theme = BoardTheme(colors: next.colors, sidebar: next.sidebar, grain: next.grain)
        BoardThemeStore().save(theme, for: boardKey)
        NotificationCenter.default.post(name: .boardThemeChanged, object: nil)
    }
}

extension Color {
    /// `RRGGBB` of the colour in sRGB.
    var hexString: String? {
        #if canImport(AppKit)
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return nil }
        let (r, g, b) = (c.redComponent, c.greenComponent, c.blueComponent)
        #else
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        #endif
        return String(format: "%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
}

/// The sidebar's surface: the sidebar colour with a little of the board's colour, and a
/// lighter or darker step as the theme's sidebar tint says.
struct BoardSidebarBackdrop: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var revision = 0

    var body: some View {
        let key = model.activeBoardKey ?? ""
        ZStack {
            Theme.sidebar
            if contrast != .increased, let theme = model.activeBoardTheme() {
                ZStack {
                    Color(hex: theme.colors[0]).opacity(BoardTheme.washAmount(dark: scheme == .dark, increasedContrast: false))
                    if theme.sidebar == .light { Color.white.opacity(scheme == .dark ? 0.04 : 0.25) }
                }
                .id("\(key)#\(revision)")
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: key)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: revision)
        .onReceive(NotificationCenter.default.publisher(for: .boardThemeChanged)) { _ in revision += 1 }
        .accessibilityHidden(true)
    }
}

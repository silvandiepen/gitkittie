import Foundation

// A board's own colours (GKT-017): one to three colours, a light or dark sidebar tint and
// optional grain. Kept per board on this device; a board with no saved theme takes one from
// its README `color:`, which does travel with the repo.

public struct BoardTheme: Codable, Equatable, Sendable {
    public enum SidebarTint: String, Codable, CaseIterable, Sendable { case dark, light }

    /// `RRGGBB` hex, one to three.
    public var colors: [String]
    public var sidebar: SidebarTint
    public var grain: Bool

    public init(colors: [String], sidebar: SidebarTint = .dark, grain: Bool = false) {
        self.colors = Array(colors.compactMap(Self.normalized).prefix(3))
        if self.colors.isEmpty { self.colors = [Self.fallback] }
        self.sidebar = sidebar
        self.grain = grain
    }

    public static let fallback = "4F8CFF"

    /// `hex` as six upper-case digits, or `nil` when it is not a colour.
    public static func normalized(_ hex: String) -> String? {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).uppercased()
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        return digits
    }

    public static let presets: [(name: String, theme: BoardTheme)] = [
        ("Ocean", BoardTheme(colors: ["2B68E0", "14B8A6"])),
        ("Dusk", BoardTheme(colors: ["7C3AED", "DB2777"])),
        ("Forest", BoardTheme(colors: ["16A34A", "0D9488"])),
        ("Ember", BoardTheme(colors: ["EA580C", "DC2626"])),
        ("Slate", BoardTheme(colors: ["64748B"])),
        ("Aurora", BoardTheme(colors: ["22D3EE", "8B5CF6", "EC4899"], grain: true)),
    ]

    static let named: [String: String] = [
        "blue": "4F8CFF", "indigo": "5E5CE6", "purple": "AF52DE", "pink": "FF2D55", "red": "FF453A", "orange": "FF9F0A",
        "yellow": "FFD60A", "green": "30D158", "mint": "63E6E2", "teal": "40C8E0", "brown": "A2845E", "gray": "8E8E93",
    ]

    /// The theme a board has before anyone picks one: its README colour.
    public static func fromColorName(_ name: String?) -> BoardTheme {
        BoardTheme(colors: [name.flatMap { named[$0] } ?? fallback])
    }

    // MARK: Contrast (WCAG)

    public static func rgb(_ hex: String) -> (r: Double, g: Double, b: Double) {
        let value = UInt32(normalized(hex) ?? fallback, radix: 16) ?? 0
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    public static func luminance(_ hex: String) -> Double {
        func channel(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let c = rgb(hex)
        return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
    }

    public static func contrast(_ a: String, _ b: String) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `hex` mixed with `other` by `amount` (0 = hex).
    public static func mix(_ hex: String, with other: String, _ amount: Double) -> String {
        let a = rgb(hex), b = rgb(other)
        func part(_ x: Double, _ y: Double) -> Int { Int(((x + (y - x) * amount) * 255).rounded()) }
        return String(format: "%02X%02X%02X", part(a.r, b.r), part(a.g, b.g), part(a.b, b.b))
    }

    /// The first colour moved towards white (dark windows) or black (light ones) until it
    /// reads at 4.5:1 on `background`. For text, links and the tint of controls.
    public func accent(on background: String, dark: Bool) -> String {
        var color = colors[0]
        let target = dark ? "FFFFFF" : "000000"
        var step = 0.0
        while Self.contrast(color, background) < 4.5, step < 1 {
            step += 0.05
            color = Self.mix(colors[0], with: target, step)
        }
        return color
    }

    /// How much of the theme's colour is washed over the window. Small, so the window's text
    /// keeps its contrast (see the tests); none under Increase Contrast.
    public static func washAmount(dark: Bool, increasedContrast: Bool) -> Double {
        increasedContrast ? 0 : (dark ? 0.14 : 0.08)
    }

    /// The window colour: `base` washed with the theme's colours. The wash stays small, so
    /// text that reads on `base` still reads (checked against 4.5:1 for `text`).
    public func window(base: String, text: String, dark: Bool, increasedContrast: Bool) -> String {
        guard !increasedContrast else { return base }
        var amount = Self.washAmount(dark: dark, increasedContrast: false)
        let tint = colors[0]
        while amount > 0 {
            let candidate = Self.mix(base, with: tint, amount)
            if Self.contrast(text, candidate) >= 4.5 { return candidate }
            amount -= 0.02
        }
        return base
    }
}

/// Themes saved on this device, by board ("repoID|folder").
public struct BoardThemeStore {
    private let defaults: UserDefaults
    private let prefix = "tasks.boardTheme."
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func theme(for boardKey: String) -> BoardTheme? {
        defaults.data(forKey: prefix + boardKey).flatMap { try? JSONDecoder().decode(BoardTheme.self, from: $0) }
    }

    public func save(_ theme: BoardTheme?, for boardKey: String) {
        if let theme, let data = try? JSONEncoder().encode(theme) { defaults.set(data, forKey: prefix + boardKey) }
        else { defaults.removeObject(forKey: prefix + boardKey) }
    }

    /// The saved theme, else the one the board's README colour gives.
    public func effective(for boardKey: String, colorName: String?) -> BoardTheme {
        theme(for: boardKey) ?? .fromColorName(colorName)
    }
}

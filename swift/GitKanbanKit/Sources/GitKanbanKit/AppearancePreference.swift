import Foundation

/// Light or dark, chosen with "Toggle Theme" in the command bar. Dark until chosen.
public enum AppearancePreference {
    public static let key = "tasks.appearance"
    public static let defaultValue = "dark"
    public static func toggled(_ current: String) -> String { current == "light" ? "dark" : "light" }
}

extension Notification.Name {
    /// A board's theme was saved; views redraw their backdrop.
    public static let boardThemeChanged = Notification.Name("tasks.boardThemeChanged")
}

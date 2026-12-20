import Foundation

struct BuildAppearance: Codable, Equatable, Sendable {
    enum Typeface: String, Codable, CaseIterable, Sendable, DesignChoice {
        case system, rounded, serif, monospaced

        var label: String {
            switch self {
            case .system: "System"
            case .rounded: "Rounded"
            case .serif: "Serif"
            case .monospaced: "Monospaced"
            }
        }
    }

    enum Mode: String, Codable, CaseIterable, Sendable, DesignChoice {
        case system, light, dark
        var label: String { rawValue.capitalized }
    }

    enum Sizing: String, Codable, CaseIterable, Sendable, DesignChoice {
        case standard, compact, spacious
        var label: String { rawValue.capitalized }

        var spacing: Int {
            switch self {
            case .standard: 16
            case .compact: 10
            case .spacious: 24
            }
        }

        var controlSize: String {
            switch self {
            case .standard: "regular"
            case .compact: "small"
            case .spacious: "large"
            }
        }
    }

    enum Corners: String, Codable, CaseIterable, Sendable, DesignChoice {
        case standard, subtle, rounded
        var label: String { rawValue.capitalized }

        var radius: Int? {
            switch self {
            case .standard: nil
            case .subtle: 6
            case .rounded: 24
            }
        }
    }

    var accentHex = ""
    var typeface = Typeface.system
    var mode = Mode.system
    var sizing = Sizing.standard
    var corners = Corners.standard

    static let standard = Self()

    var hasValidAccent: Bool { cleanAccent.isEmpty || accent != nil }
    var accent: UInt32? {
        guard cleanAccent.utf8.count == 6, cleanAccent.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return UInt32(cleanAccent, radix: 16)
    }

    var notes: String {
        let color = accent.map { String(format: "#%06X", $0) } ?? "System accent"
        return """
            - Accent: \(color)
            - Typography: \(typeface.label)
            - Appearance: \(mode.label)
            - Sizing: \(sizing.label)
            - Corners: \(corners.label)
            """
    }

    private var cleanAccent: String {
        let text = accentHex.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("#") ? String(text.dropFirst()) : text
    }
}

protocol DesignChoice: Hashable {
    var label: String { get }
}

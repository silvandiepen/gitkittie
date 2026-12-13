import Foundation

enum TerminalDraftError: LocalizedError {
    case length
    case controlCharacters
    case multiline
    case delivery

    var errorDescription: String? {
        switch self {
        case .length:
            "Enter up to 8 KB of text at a time."
        case .controlCharacters:
            "Remove tabs and other control characters, or use the live keyboard."
        case .multiline:
            "This terminal mode accepts one line at a time. Send one line or use the live keyboard."
        case .delivery:
            "Delivery couldn’t be confirmed. Check the terminal output before retrying."
        }
    }
}

/// The bytes that type a drafted message into a session: a bracketed paste when the program
/// accepts one (so line breaks stay line breaks), then Return when the draft is submitted.
enum TerminalDraftPayload {
    static func make(_ text: String, submit: Bool, bracketed: Bool) throws -> Data {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty, normalized.utf8.count <= 8000 else { throw TerminalDraftError.length }
        guard normalized.unicodeScalars.allSatisfy({
            ($0.value >= 0x20 && !(0x7f...0x9f).contains($0.value)) || $0 == "\n"
        }) else { throw TerminalDraftError.controlCharacters }
        guard bracketed || !normalized.contains("\n") else { throw TerminalDraftError.multiline }
        let paste = bracketed ? "\u{1b}[200~\(normalized)\u{1b}[201~" : normalized
        return Data((paste + (submit ? "\r" : "")).utf8)
    }
}

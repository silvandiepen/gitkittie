import Foundation
import Security

/// The person's Anthropic API key, on this device only: a synchronizable Keychain item, so iCloud Keychain carries it
/// from the Mac to the iPhone. It is never shown again, never logged and never sent to a host.
enum TerminalAnthropicKey {
    static let service = "app.gitkittie.terminal.anthropic"
    static let account = "api-key"

    private static func base(synchronizable: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue as Any : kCFBooleanFalse as Any
        ]
        #if os(macOS)
        // Synchronizable items live in the data protection keychain on the Mac.
        if synchronizable { query[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return query
    }

    /// What `save` did: the key is kept and syncs, or is kept on this device only (the Mac build has no keychain
    /// access group to sync with).
    enum Stored { case syncing, deviceOnly }

    static func isPlausible(_ key: String) -> Bool {
        key.range(of: #"^[A-Za-z0-9_\-]{20,300}$"#, options: .regularExpression) != nil
    }

    @discardableResult
    static func save(_ key: String) throws -> Stored {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPlausible(trimmed) else { throw TerminalAIDraftError.api("That doesn’t look like an Anthropic API key.") }
        remove()
        for (synchronizable, result) in [(true, Stored.syncing), (false, .deviceOnly)] {
            var attributes = base(synchronizable: synchronizable)
            attributes[kSecValueData as String] = Data(trimmed.utf8)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecSuccess { return result }
            guard synchronizable, status == errSecMissingEntitlement else {
                throw TerminalAIDraftError.api("The key couldn’t be saved in the Keychain (\(status)).")
            }
        }
        throw TerminalAIDraftError.api("The key couldn’t be saved in the Keychain.")
    }

    static func load() -> String? {
        for synchronizable in [true, false] {
            var query = base(synchronizable: synchronizable)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
               let key = String(data: data, encoding: .utf8), !key.isEmpty { return key }
        }
        return nil
    }

    static var isSaved: Bool { load() != nil }

    static func remove() {
        for synchronizable in [true, false] { SecItemDelete(base(synchronizable: synchronizable) as CFDictionary) }
    }
}

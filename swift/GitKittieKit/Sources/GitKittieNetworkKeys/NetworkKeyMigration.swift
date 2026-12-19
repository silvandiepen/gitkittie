import Foundation
import Security

/// Where an app kept an AI key before the shared store: a per-app keychain item, or (Tasks) a UserDefaults entry.
public struct LegacyKeySource: Sendable {
    public let read: @Sendable () -> String?
    public let remove: @Sendable () -> Void

    public init(read: @escaping @Sendable () -> String?, remove: @escaping @Sendable () -> Void) {
        self.read = read
        self.remove = remove
    }

    /// A generic-password item the app saved itself.
    public static func keychainItem(service: String, account: String,
                                    synchronizable: Bool = false,
                                    dataProtection: Bool = false) -> LegacyKeySource {
        func query() -> [String: Any] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: synchronizable
            ]
            #if os(macOS)
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
            #endif
            return query
        }
        return LegacyKeySource(
            read: {
                var request = query()
                request[kSecReturnData as String] = true
                request[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: CFTypeRef?
                guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
                      let data = result as? Data else { return nil }
                return String(data: data, encoding: .utf8)
            },
            remove: { _ = SecItemDelete(query() as CFDictionary) }
        )
    }
}

/// What a migration did.
public enum NetworkKeyMigration: Equatable, Sendable {
    /// There was nothing to move.
    case nothingToMove
    /// The key was copied into the store, read back and found equal, and the old item was removed.
    case moved(NetworkKeyReach)
    /// The old item was left alone: the store already holds a different key, or the old value is not a plausible
    /// key, or the copy could not be verified. Nothing was lost.
    case keptLegacy
}

extension NetworkKeyStore {
    /// Move a key from the app's old storage into the shared store, once. The old item is only deleted after the
    /// copy has been read back and matches, so a failure never loses a key.
    ///
    /// Also promotes a key an earlier build kept device-only into the shared group, once this build can write there.
    @discardableResult
    public func migrate(from legacy: LegacyKeySource, for provider: NetworkKeyProvider) -> NetworkKeyMigration {
        promoteDeviceOnlyKey(for: provider)

        guard let old = legacy.read()?.trimmingCharacters(in: .whitespacesAndNewlines), !old.isEmpty else {
            return .nothingToMove
        }
        if let current = key(for: provider) {
            // The store wins. An identical old copy is only a duplicate, so it goes.
            guard current == old else { return .keptLegacy }
            legacy.remove()
            return .moved(savedReach(for: provider) ?? .thisDeviceOnly)
        }
        guard Self.isPlausible(old, for: provider),
              let reach = try? save(old, for: provider),
              key(for: provider) == old else { return .keptLegacy }
        legacy.remove()
        return .moved(reach)
    }

    private func promoteDeviceOnlyKey(for provider: NetworkKeyProvider) {
        guard savedReach(for: provider) == .thisDeviceOnly,
              reachForNewKey() == .sharedAcrossApps,
              let key = key(for: provider) else { return }
        // `save` removes the device-only copy after the shared one is written.
        _ = try? save(key, for: provider)
    }
}

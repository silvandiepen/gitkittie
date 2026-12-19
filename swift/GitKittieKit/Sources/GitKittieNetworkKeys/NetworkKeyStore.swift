import Foundation
import Security

/// The AI providers GitKittie apps keep an API key for. The raw value is the keychain account name, so it
/// never changes once shipped.
public enum NetworkKeyProvider: String, CaseIterable, Sendable {
    case openai
    case anthropic
    case gemini
}

/// How far a stored key reaches.
public enum NetworkKeyReach: Equatable, Sendable {
    /// In iCloud Keychain, in the access group every GitKittie app is signed with.
    case sharedAcrossApps
    /// Kept in this app's own keychain on this device only: the build is not signed for the shared group.
    case thisDeviceOnly

    /// The line a settings screen shows under the key field.
    public var label: String {
        switch self {
        case .sharedAcrossApps: return "Shared with all GitKittie apps on your devices (iCloud Keychain)"
        case .thisDeviceOnly: return "This device only"
        }
    }
}

public enum NetworkKeyError: LocalizedError, Equatable, Sendable {
    case implausible(NetworkKeyProvider)
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .implausible(provider):
            return "That doesn’t look like \(provider.articleName) API key."
        case let .keychain(status):
            return "The key couldn’t be saved in the Keychain (\(status))."
        }
    }
}

private extension NetworkKeyProvider {
    var articleName: String {
        switch self {
        case .openai: return "an OpenAI"
        case .anthropic: return "an Anthropic"
        case .gemini: return "a Google Gemini"
        }
    }
}

/// One AI key store for every GitKittie app: Terminal, Tasks and whatever comes next.
///
/// A key is a generic-password item that is synchronizable (iCloud Keychain) and sits in the shared keychain
/// access group, so the key a person types in one app is there in the others, on every device. State lives in the
/// person's own keychain, not on a server. Keys are never logged and never leave the keychain except as the value
/// returned to the caller.
///
/// A build that is not signed for the shared group (an unsigned test run, a Developer ID build without the
/// entitlement) cannot write there. It keeps the key in its own keychain, on this device only, and says so through
/// `NetworkKeyReach.thisDeviceOnly`.
public struct NetworkKeyStore: Sendable {
    /// The keychain access group every GitKittie app is entitled to (team prefix + shared id).
    public static let sharedAccessGroup = "38MGF83L2L.app.hakobs.gitkittie.shared"
    public static let defaultService = "app.hakobs.gitkittie.network.ai-key"

    private let service: String
    private let accessGroup: String?
    private let usesDataProtectionKeychain: Bool

    /// - Parameters:
    ///   - service: the keychain service of every item. Tests pass a unique one.
    ///   - accessGroup: the shared group. `nil` makes this a device-only store (tests).
    ///   - usesDataProtectionKeychain: macOS only. Synchronizable items live in the data protection keychain there.
    public init(service: String = NetworkKeyStore.defaultService,
                accessGroup: String? = NetworkKeyStore.sharedAccessGroup,
                usesDataProtectionKeychain: Bool = true) {
        self.service = service
        self.accessGroup = accessGroup
        self.usesDataProtectionKeychain = usesDataProtectionKeychain
    }

    // MARK: Reading

    /// The saved key for a provider, from the shared item first, then the device-only one.
    public func key(for provider: NetworkKeyProvider) -> String? {
        read(provider, tier: .shared) ?? read(provider, tier: .local)
    }

    /// Where the saved key for a provider lives, or `nil` when none is saved.
    public func savedReach(for provider: NetworkKeyProvider) -> NetworkKeyReach? {
        if read(provider, tier: .shared) != nil { return .sharedAcrossApps }
        if read(provider, tier: .local) != nil { return .thisDeviceOnly }
        return nil
    }

    /// What a new key would get in this build: shared when the keychain accepts the group, otherwise this device.
    public func reachForNewKey() -> NetworkKeyReach {
        guard accessGroup != nil else { return .thisDeviceOnly }
        var query = baseQuery(provider: .openai, tier: .shared)
        query[kSecReturnData as String] = false
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecItemNotFound ? .sharedAcrossApps : .thisDeviceOnly
    }

    // MARK: Writing

    /// Save a key. Replaces an earlier key for the provider in both places, so a stale device-only copy cannot
    /// shadow a shared one. Returns where the key ended up.
    @discardableResult
    public func save(_ raw: String, for provider: NetworkKeyProvider) throws -> NetworkKeyReach {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPlausible(key, for: provider) else { throw NetworkKeyError.implausible(provider) }

        let tiers: [(Tier, NetworkKeyReach)] = accessGroup == nil
            ? [(.local, .thisDeviceOnly)]
            : [(.shared, .sharedAcrossApps), (.local, .thisDeviceOnly)]
        for (tier, reach) in tiers {
            let status = write(Data(key.utf8), provider: provider, tier: tier)
            if status == errSecSuccess {
                // The key now lives in one place only.
                if tier == .shared { _ = SecItemDelete(baseQuery(provider: provider, tier: .local) as CFDictionary) }
                return reach
            }
            // Only a missing entitlement means "this build cannot use the group"; any other failure is real.
            guard tier == .shared, status == errSecMissingEntitlement else { throw NetworkKeyError.keychain(status) }
        }
        throw NetworkKeyError.keychain(errSecMissingEntitlement)
    }

    /// Remove the key for a provider everywhere it is kept.
    public func remove(for provider: NetworkKeyProvider) throws {
        for tier in [Tier.shared, .local] {
            let status = SecItemDelete(baseQuery(provider: provider, tier: tier) as CFDictionary)
            let missing = status == errSecItemNotFound
                || (tier == .shared && status == errSecMissingEntitlement)
            guard status == errSecSuccess || missing else { throw NetworkKeyError.keychain(status) }
        }
    }

    // MARK: Plausibility

    /// A cheap shape check, so a pasted sentence or a half-copied key is caught before it is saved. It does not
    /// ask the provider, and it does not insist on a prefix: OpenAI-compatible hosts use their own.
    public static func isPlausible(_ key: String, for provider: NetworkKeyProvider) -> Bool {
        switch provider {
        case .anthropic:
            return key.range(of: #"^[A-Za-z0-9_\-]{20,300}$"#, options: .regularExpression) != nil
        case .openai, .gemini:
            return (8...512).contains(key.utf8.count)
                && key.unicodeScalars.allSatisfy { (0x21...0x7e).contains($0.value) }
        }
    }

    // MARK: Keychain plumbing

    private enum Tier { case shared, local }

    private func baseQuery(provider: NetworkKeyProvider, tier: Tier) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue
        ]
        if tier == .shared, let accessGroup {
            query[kSecAttrSynchronizable as String] = true
            query[kSecAttrAccessGroup as String] = accessGroup
            #if os(macOS)
            if usesDataProtectionKeychain { query[kSecUseDataProtectionKeychain as String] = true }
            #endif
        } else {
            query[kSecAttrSynchronizable as String] = false
        }
        return query
    }

    private func read(_ provider: NetworkKeyProvider, tier: Tier) -> String? {
        // A store without a group has no shared tier.
        if tier == .shared, accessGroup == nil { return nil }
        var query = baseQuery(provider: provider, tier: tier)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    private func write(_ data: Data, provider: NetworkKeyProvider, tier: Tier) -> OSStatus {
        let query = baseQuery(provider: provider, tier: tier)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update != errSecItemNotFound { return update }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil)
    }
}

import Foundation
import GitKittieKit
import GitKittieNetworkKeys

/// Tasks' view of the shared GitKittie key store: which stored key an AIPont provider uses, and what the AI
/// settings say about where the key is kept.
public struct TasksNetworkKeys: Sendable {
    public let store: NetworkKeyStore

    public init(store: NetworkKeyStore = NetworkKeyStore()) {
        self.store = store
    }

    /// The key slot of an AIPont provider. The on-device model has no key.
    public func provider(for provider: AIPontProvider) -> NetworkKeyProvider? {
        switch provider {
        case .openAICompatible: return .openai
        case .anthropic: return .anthropic
        case .gemini: return .gemini
        case .onDevice: return nil
        }
    }

    /// The saved key for an AIPont provider, or `nil`.
    public func key(for aiProvider: AIPontProvider) -> String? {
        provider(for: aiProvider).flatMap { store.key(for: $0) }
    }

    /// "Shared with all GitKittie apps on your devices (iCloud Keychain)" or "This device only".
    public func reachNote(for aiProvider: AIPontProvider) -> String {
        guard let provider = provider(for: aiProvider) else { return NetworkKeyReach.thisDeviceOnly.label }
        return (store.savedReach(for: provider) ?? store.reachForNewKey()).label
    }
}

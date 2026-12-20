import Foundation
import NetworkExtension

@MainActor
enum DeviceInstallConnection {
    static func connect() async throws -> NETunnelProviderManager {
        guard let identifier = Bundle.main.bundleIdentifier.map({ $0 + ".device-tunnel" }) else {
            throw ConnectionError.missingBundleID
        }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let existing = managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier
        }
        let manager = existing ?? NETunnelProviderManager()
        if existing == nil || !manager.isEnabled {
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = identifier
            configuration.serverAddress = "10.7.0.1"
            manager.protocolConfiguration = configuration
            manager.localizedDescription = "GitKittie Build local device connection"
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }

        if manager.connection.status == .connected { return manager }
        if manager.connection.status != .connecting { try manager.connection.startVPNTunnel() }
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(500))
            switch manager.connection.status {
            case .connected: return manager
            case .invalid: throw ConnectionError.unavailable
            default: continue
            }
        }
        manager.connection.stopVPNTunnel()
        throw ConnectionError.notConnected
    }

    private enum ConnectionError: LocalizedError {
        case missingBundleID, unavailable, notConnected

        var errorDescription: String? {
            switch self {
            case .missingBundleID: "GitKittie Build is missing its app identifier."
            case .unavailable: "The local device connection is unavailable."
            case .notConnected: "The local device connection did not start. Check the VPN permission in Settings."
            }
        }
    }
}

import NetworkExtension

// Based on LocalDevVPN by the SideStore Team. See LocalDevVPN-LICENSE.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let localAddress = "10.7.1.1"
    private static let peerAddress = "10.7.0.1"
    private static let hostMask = "255.255.255.255"
    private static let localBytes: [UInt8] = [10, 7, 1, 1]
    private static let peerBytes: [UInt8] = [10, 7, 0, 1]

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let routes = NEIPv4Settings(addresses: [Self.localAddress], subnetMasks: [Self.hostMask])
        routes.includedRoutes = [NEIPv4Route(destinationAddress: Self.peerAddress, subnetMask: Self.hostMask)]
        routes.excludedRoutes = [.default()]
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.peerAddress)
        settings.ipv4Settings = routes
        setTunnelNetworkSettings(settings) { [weak self] error in
            if error == nil { self?.reflectPackets() }
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    private func reflectPackets() {
        packetFlow.readPacketObjects { [weak self] packets in
            guard let self else { return }
            let reflected = packets.compactMap(Self.reflect)
            if !reflected.isEmpty { self.packetFlow.writePacketObjects(reflected) }
            self.reflectPackets()
        }
    }

    private static func reflect(_ packet: NEPacket) -> NEPacket? {
        var bytes = packet.data
        guard packet.protocolFamily == sa_family_t(AF_INET), bytes.count >= 20,
              bytes[0] >> 4 == 4, Array(bytes[12..<16]) == localBytes,
              Array(bytes[16..<20]) == peerBytes else { return nil }
        bytes.replaceSubrange(12..<16, with: peerBytes)
        bytes.replaceSubrange(16..<20, with: localBytes)
        return NEPacket(data: bytes, protocolFamily: packet.protocolFamily)
    }
}

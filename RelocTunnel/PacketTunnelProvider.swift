import Foundation
import NetworkExtension

/// Packet-tunnel provider that owns a single, deliberately tiny job: make
/// \`gs-loc.apple.com\` / \`gs-loc-cn.apple.com\` unresolvable.
///
/// Why this is the whole fix: \`locationd\`'s \`CLNmeaScreener\` cross-checks the position coming from
/// the virtual MFi accessory against a Wi-Fi/cell position it looks up through the gs-loc service.
/// When the two disagree by more than ~15 km the NMEA stream is rejected and the simulated fix
/// snaps back to the real one. Cut the lookup off and the screener has nothing to disagree with, so
/// the accessory fix is adopted at any distance — no Airplane Mode, no Location Services toggle,
/// no third-party proxy app.
///
/// The tunnel is a split tunnel: the only route it claims is 10.7.7.1/32, and the DNS settings are
/// scoped with \`matchDomains\` to the blocked hosts. Every other packet — Maps tiles, search,
/// routing, the rest of the internet — never enters the tunnel.
final class RelocTunnelProvider: NEPacketTunnelProvider {

    private enum Constants {
        static let fallbackBlockedHosts = ["gs-loc.apple.com", "gs-loc-cn.apple.com"]
        /// Address the tunnel hands to the system as its DNS server. Never leaves the device.
        static let serverAddress = "10.7.7.1"
        static let clientAddress = "10.7.7.2"
        static let dnsPort: UInt16 = 53
        /// Real resolvers used only when a query slips past \`matchDomains\`. Never for blocked hosts.
        static let relayTargets = ["223.5.5.5", "119.29.29.29", "1.1.1.1"]
        static let relayTimeoutMilliseconds: Int32 = 900
        static let maxInflightRelays = 24
    }

    private static let serverAddressBytes: [UInt8] = [10, 7, 7, 1]

    private let relayQueue = DispatchQueue(label: "dev.reloc.tunnel.relay", qos: .userInitiated)
    private var blockedHosts: [String] = Constants.fallbackBlockedHosts
    private var isRunning = false
    private var inflightRelays = 0

    // MARK: - Lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let providerConfiguration = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        blockedHosts = Self.stringArray(options?["blockedHosts"])
            ?? Self.stringArray(providerConfiguration?["blockedHosts"])
            ?? Constants.fallbackBlockedHosts
        let matchDomains = Self.stringArray(options?["matchDomains"]) ?? blockedHosts

        NSLog("[RelocTunnel] start; blocking %@", blockedHosts.joined(separator: ","))

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Constants.serverAddress)

        let ipv4 = NEIPv4Settings(addresses: [Constants.clientAddress], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: Constants.serverAddress, subnetMask: "255.255.255.255")]
        settings.ipv4Settings = ipv4

        let dns = NEDNSSettings(servers: [Constants.serverAddress])
        dns.matchDomains = matchDomains
        dns.matchDomainsNoSearch = true
        settings.dnsSettings = dns
        settings.mtu = 1500

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else {
                completionHandler(error)
                return
            }
            if let error {
                NSLog("[RelocTunnel] setTunnelNetworkSettings failed: %@", error.localizedDescription)
                completionHandler(error)
                return
            }
            self.isRunning = true
            self.readLoop()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        NSLog("[RelocTunnel] stop; reason=%d", reason.rawValue)
        isRunning = false
        completionHandler()
    }

    // MARK: - Packet loop

    private func readLoop() {
        guard isRunning else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.isRunning else { return }
            var replies: [Data] = []
            for (index, packet) in packets.enumerated() {
                let family = index < protocols.count ? protocols[index].int32Value : 0
                guard family == AF_INET else { continue }
                if let reply = self.handleIPv4(packet) {
                    replies.append(reply)
                }
            }
            if !replies.isEmpty {
                let families = replies.map { _ in NSNumber(value: AF_INET) }
                self.packetFlow.writePackets(replies, withProtocols: families)
            }
            self.readLoop()
        }
    }

    /// Answers UDP/53 traffic addressed to the tunnel's fake resolver.
    private func handleIPv4(_ packet: Data) -> Data? {
        let bytes = [UInt8](packet)
        guard bytes.count >= 28 else { return nil }
        guard bytes[0] >> 4 == 4 else { return nil }

        let headerLength = Int(bytes[0] & 0x0F) * 4
        guard headerLength >= 20, bytes.count >= headerLength + 8 else { return nil }
        guard bytes[9] == 17 else { return nil } // UDP only

        let sourceAddress = Array(bytes[12..<16])
        let destinationAddress = Array(bytes[16..<20])
        guard destinationAddress == Self.serverAddressBytes else { return nil }

        let udpOffset = headerLength
        let sourcePort = UInt16(bytes[udpOffset]) << 8 | UInt16(bytes[udpOffset + 1])
        let destinationPort = UInt16(bytes[udpOffset + 2]) << 8 | UInt16(bytes[udpOffset + 3])
        guard destinationPort == Constants.dnsPort else { return nil }

        let udpLength = Int(bytes[udpOffset + 4]) << 8 | Int(bytes[udpOffset + 5])
        let payloadStart = udpOffset + 8
        let payloadEnd = min(bytes.count, udpOffset + max(8, udpLength))
        guard payloadEnd > payloadStart else { return nil }

        let query = Data(bytes[payloadStart..<payloadEnd])
        let name = DNSMessage.questionName(query) ?? ""

        if DNSMessage.matchesBlocked(name, hosts: blockedHosts) {
            guard let reply = DNSMessage.nxdomainReply(for: query) else { return nil }
            NSLog("[RelocTunnel] NXDOMAIN %@", name)
            return Self.buildUDPv4(
                sourceAddress: Self.serverAddressBytes,
                sourcePort: Constants.dnsPort,
                destinationAddress: sourceAddress,
                destinationPort: sourcePort,
                payload: reply
            )
        }

        relay(query: query, clientAddress: sourceAddress, clientPort: sourcePort)
        return nil
    }

    /// Safety net only: \`matchDomains\` should keep every other query away from the tunnel, but if a
    /// resolver ever routes something else here the answer must still come back, not time out.
    private func relay(query: Data, clientAddress: [UInt8], clientPort: UInt16) {
        relayQueue.async { [weak self] in
            guard let self else { return }
            guard self.inflightRelays < Constants.maxInflightRelays else { return }
            self.inflightRelays += 1
            defer { self.inflightRelays = max(0, self.inflightRelays - 1) }

            var answer: Data?
            for target in Constants.relayTargets {
                if let received = Self.exchange(query, target: target) {
                    answer = received
                    break
                }
            }
            let payload = answer ?? DNSMessage.servfailReply(for: query)
            guard let payload else { return }
            let packet = Self.buildUDPv4(
                sourceAddress: Self.serverAddressBytes,
                sourcePort: Constants.dnsPort,
                destinationAddress: clientAddress,
                destinationPort: clientPort,
                payload: payload
            )
            self.packetFlow.writePackets([packet], withProtocols: [NSNumber(value: AF_INET)])
        }
    }

    // MARK: - Wire helpers

    private static func stringArray(_ value: Any?) -> [String]? {
        if let array = value as? [String], !array.isEmpty { return array }
        if let array = value as? NSArray { 
            let strings = array.compactMap { $0 as? String }
            return strings.isEmpty ? nil : strings
        }
        return nil
    }

    /// One blocking UDP round-trip to a real resolver, with a hard deadline.
    private static func exchange(_ query: Data, target: String) -> Data? {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = Constants.dnsPort.bigEndian
        guard inet_pton(AF_INET, target, &address.sin_addr) == 1 else { return nil }

        let sent: Int = withUnsafePointer(to: &address) { addressPointer in
            addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                query.withUnsafeBytes { rawBuffer in
                    sendto(
                        descriptor,
                        rawBuffer.baseAddress,
                        rawBuffer.count,
                        0,
                        socketAddress,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }
        guard sent == query.count else { return nil }

        var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pollDescriptor, 1, Constants.relayTimeoutMilliseconds)
        guard ready > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: 4096)
        let received = recv(descriptor, &buffer, buffer.count, 0)
        guard received > 0 else { return nil }
        return Data(buffer[0..<received])
    }

    /// IPv4 + UDP packet with correct header and pseudo-header checksums.
    private static func buildUDPv4(
        sourceAddress: [UInt8],
        sourcePort: UInt16,
        destinationAddress: [UInt8],
        destinationPort: UInt16,
        payload: Data
    ) -> Data {
        let payloadBytes = [UInt8](payload)
        let udpLength = 8 + payloadBytes.count
        let totalLength = 20 + udpLength
        var packet = [UInt8](repeating: 0, count: totalLength)

        packet[0] = 0x45                       // IPv4, 5 words
        packet[1] = 0x00                       // DSCP / ECN
        packet[2] = UInt8((totalLength >> 8) & 0xFF)
        packet[3] = UInt8(totalLength & 0xFF)
        packet[4] = 0x00                       // identification
        packet[5] = 0x00
        packet[6] = 0x40                       // don't fragment
        packet[7] = 0x00
        packet[8] = 64                         // TTL
        packet[9] = 17                         // UDP
        packet[10] = 0x00                      // checksum placeholder
        packet[11] = 0x00
        for index in 0..<4 {
            packet[12 + index] = sourceAddress[index]
            packet[16 + index] = destinationAddress[index]
        }
        let headerChecksum = checksum(packet, count: 20)
        packet[10] = UInt8((headerChecksum >> 8) & 0xFF)
        packet[11] = UInt8(headerChecksum & 0xFF)

        packet[20] = UInt8((sourcePort >> 8) & 0xFF)
        packet[21] = UInt8(sourcePort & 0xFF)
        packet[22] = UInt8((destinationPort >> 8) & 0xFF)
        packet[23] = UInt8(destinationPort & 0xFF)
        packet[24] = UInt8((udpLength >> 8) & 0xFF)
        packet[25] = UInt8(udpLength & 0xFF)
        packet[26] = 0x00                      // checksum placeholder
        packet[27] = 0x00
        for index in 0..<payloadBytes.count {
            packet[28 + index] = payloadBytes[index]
        }

        var pseudoHeader: [UInt8] = []
        pseudoHeader.append(contentsOf: sourceAddress)
        pseudoHeader.append(contentsOf: destinationAddress)
        pseudoHeader.append(0x00)
        pseudoHeader.append(17)
        pseudoHeader.append(UInt8((udpLength >> 8) & 0xFF))
        pseudoHeader.append(UInt8(udpLength & 0xFF))
        let segment = Array(packet[20..<totalLength])
        let udpChecksum = checksum(pseudoHeader + segment, count: pseudoHeader.count + segment.count)
        let transmitted = udpChecksum == 0 ? 0xFFFF : udpChecksum
        packet[26] = UInt8((transmitted >> 8) & 0xFF)
        packet[27] = UInt8(transmitted & 0xFF)

        return Data(packet)
    }

    /// RFC 1071 one's-complement checksum.
    private static func checksum(_ bytes: [UInt8], count: Int) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < count {
            sum += UInt32(bytes[index]) << 8
        }
        while sum >> 16 != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return UInt16(~sum & 0xFFFF)
    }
}

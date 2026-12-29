import Darwin
import Foundation
import NetworkExtension
import os.log

/// Apple Packet Tunnel Provider bridge for the shared ETUZA Rust packet engine.
///
/// The companion app must start its DNSTT/SSH or Slipstream/SSH transport
/// service first, expose its local SOCKS5 endpoint, and pass transport_ready=true.
/// The provider never falls back to direct internet if that prerequisite fails.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let logger = Logger(subsystem: "com.etuza.tunnelplus.packet-tunnel", category: "provider")
    private var engine: OpaquePointer?
    private var packetPollTimer: DispatchSourceTimer?
    private var isStopping = false
    private var mtu: Int = 1400

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard
            let tunnelProtocol = protocolConfiguration as? NETunnelProviderProtocol,
            let configuration = tunnelProtocol.providerConfiguration,
            let profileID = configuration["profile_id"] as? String,
            let profileData = ETUZASecureStore.read("profile:\(profileID)"),
            let profile = try? JSONDecoder().decode(ETUZAServerProfile.self, from: profileData),
            profile.enabled
        else {
            completionHandler(providerError(
                code: 1,
                message: "The selected ETUZA server profile is missing, disabled, or unavailable in the shared Keychain."
            ))
            return
        }

        guard configuration["transport_ready"] as? Bool == true else {
            completionHandler(providerError(
                code: 2,
                message: "The selected server profile is saved, but its in-extension DNSTT/SSH or Slipstream/SSH transport is not ready. The VPN has not changed system routes."
            ))
            return
        }

        guard
            let proxyHost = configuration["proxy_host"] as? String,
            let proxyPort = configuration["proxy_port"] as? Int
        else {
            completionHandler(providerError(code: 3, message: "The local SOCKS5 endpoint is missing from the VPN configuration."))
            return
        }

        let protocolName = profile.tunnelType
        let selectedProtocol: UInt8
        switch protocolName {
        case "dnstt_ssh":
            selectedProtocol = 0
        case "slipstream_ssh":
            selectedProtocol = 1
        default:
            completionHandler(providerError(code: 4, message: "Unsupported ETUZA tunnel protocol."))
            return
        }

        mtu = configuration["mtu"] as? Int ?? 1400
        guard (576...1500).contains(mtu),
              (1...65535).contains(proxyPort),
              !proxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            completionHandler(providerError(code: 3, message: "The local SOCKS5 endpoint or MTU is invalid."))
            return
        }

        let handle: OpaquePointer? = proxyHost.withCString { host in
            etuza_ios_engine_start(host, UInt16(proxyPort), UInt16(mtu), selectedProtocol)
        }
        guard let handle else {
            completionHandler(providerError(
                code: 4,
                message: "The shared ETUZA packet engine could not start. Check the local SOCKS5 transport service."
            ))
            return
        }
        engine = handle
        isStopping = false

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(
            addresses: ["198.18.0.1"],
            subnetMasks: ["255.255.0.0"]
        )
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(
            addresses: ["fd00:6574:757a::2"],
            networkPrefixLengths: [64]
        )
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6

        let dnsServer = normalizedResolverAddress(profile.dnsResolver)
        let dns = NEDNSSettings(servers: [dnsServer])
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        settings.mtu = NSNumber(value: mtu)

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else {
                completionHandler(NSError(
                    domain: "ETUZAPacketTunnel",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "The ETUZA packet tunnel provider was released."]
                ))
                return
            }

            if let error {
                self.stopEngine()
                completionHandler(error)
                return
            }

            self.startPacketFlow()
            self.startOutboundPolling()
            self.logger.info("ETUZA Packet Tunnel started for protocol \(protocolName, privacy: .public)")
            completionHandler(nil)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        isStopping = true
        packetPollTimer?.cancel()
        packetPollTimer = nil
        stopEngine()
        logger.info("ETUZA Packet Tunnel stopped, reason=\(reason.rawValue)")
        // Explicitly restore the previous interface, DNS and route settings.
        setTunnelNetworkSettings(nil) { _ in
            completionHandler()
        }
    }

    private func startPacketFlow() {
        guard !isStopping else { return }
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self, !self.isStopping else { return }

            if let handle = self.engine {
                for packet in packets {
                    let result = packet.withUnsafeBytes { rawBuffer -> Int32 in
                        guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                            return -1
                        }
                        return etuza_ios_engine_push_packet(handle, baseAddress, packet.count)
                    }

                    if result == -2 {
                        self.logger.debug("ETUZA packet input queue full; packet will be dropped")
                    } else if result != 0 {
                        self.logger.error("ETUZA rejected an iOS packet, result=\(result)")
                    }
                }
            }

            self.startPacketFlow()
        }
    }

    private func startOutboundPolling() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.etuza.packet-tunnel.output"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            self?.drainOutboundPackets()
        }
        packetPollTimer = timer
        timer.resume()
    }

    private func drainOutboundPackets() {
        guard !isStopping, let handle = engine else { return }

        var packets = [Data]()
        var protocols = [NSNumber]()
        var buffer = [UInt8](repeating: 0, count: max(mtu, 1500))

        for _ in 0..<128 {
            var length = 0
            let result = buffer.withUnsafeMutableBufferPointer { pointer -> Int32 in
                guard let baseAddress = pointer.baseAddress else { return -1 }
                return etuza_ios_engine_read_packet(handle, baseAddress, pointer.count, &length)
            }

            if result == 0 { break }
            guard result == 1, length > 0, length <= buffer.count else {
                if result < 0 {
                    logger.error("ETUZA outbound packet read failed, result=\(result)")
                }
                break
            }

            let packet = Data(buffer[0..<length])
            let version = buffer[0] >> 4
            let family: NSNumber
            switch version {
            case 4:
                family = NSNumber(value: AF_INET)
            case 6:
                family = NSNumber(value: AF_INET6)
            default:
                continue
            }
            packets.append(packet)
            protocols.append(family)
        }

        if !packets.isEmpty {
            _ = packetFlow.writePackets(packets, withProtocols: protocols)
        }
    }

    private func stopEngine() {
        guard let handle = engine else { return }
        engine = nil
        etuza_ios_engine_stop(handle)
    }

    private func normalizedResolverAddress(_ rawValue: String?) -> String {
        var value = (rawValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("udp://") {
            value = String(value.dropFirst(6))
        }
        if value.hasPrefix("["), let closing = value.firstIndex(of: "]") {
            value = String(value[value.index(after: value.startIndex)..<closing])
        } else if value.filter({ $0 == ":" }).count == 1,
                  let separator = value.lastIndex(of: ":"),
                  value[value.index(after: separator)...].allSatisfy(\.isNumber) {
            value = String(value[..<separator])
        }

        var ipv4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return value
        }
        var ipv6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return value
        }
        logger.warning("ETUZA DNS resolver is not an IP address; using 8.8.8.8 fallback")
        return "8.8.8.8"
    }

    private func providerError(code: Int, message: String) -> NSError {
        NSError(
            domain: "ETUZAPacketTunnel",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

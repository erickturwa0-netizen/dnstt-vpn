import Darwin
import Foundation
import NetworkExtension
import os.log

/// Apple Packet Tunnel Provider bridge for the shared ETUZA Rust packet engine.
///
/// Starts the native DNSTT underlay, pinned SSH/SOCKS5 and shared Rust packet
/// engine inside the Packet Tunnel extension. DNS resolver routes are excluded
/// from the tunnel to prevent the outer DNS transport from looping into itself.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let logger = Logger(subsystem: "com.etuza.tunnelplus.packet-tunnel", category: "provider")
    private var engine: OpaquePointer?
    private var dnsttHandle: EtuzaDnsttHandle = 0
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

        let protocolName = profile.tunnelType
        guard protocolName == "dnstt_ssh" || protocolName == "slipstream_ssh" else {
            completionHandler(providerError(code: 2, message: "Unsupported ETUZA tunnel protocol."))
            return
        }

        guard
            let sshUsername = profile.sshUsername,
            !sshUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let sshPassword = profile.sshPassword,
            !sshPassword.isEmpty,
            let fingerprint = profile.sshHostFingerprint,
            fingerprint.hasPrefix("SHA256:")
        else {
            completionHandler(providerError(
                code: 3,
                message: "The server profile needs an SSH username, password and verified SHA256 host-key fingerprint."
            ))
            return
        }

        mtu = configuration["mtu"] as? Int ?? 1400
        guard (576...1500).contains(mtu) else {
            completionHandler(providerError(code: 3, message: "The VPN interface MTU is invalid."))
            return
        }

        let underlayDNS: String
        do {
            underlayDNS = try validatedResolverIPAddress(profile.dnsResolver)
        } catch {
            completionHandler(error)
            return
        }
        // Keep the outer DNS tunnel resolver outside the VPN. Normal device
        // DNS uses a different resolver address, which is routed through TUN
        // and forwarded by the packet engine over the SSH/SOCKS5 connection.
        let dnsServer = systemDNSResolver(avoiding: underlayDNS)

        // The Packet Tunnel extension owns the underlay, SSH and packet engine.
        // DNSTT uses the embedded Go client; Slipstream uses the embedded Rust QUIC runtime.
        let handle: OpaquePointer?
        switch protocolName {
        case "dnstt_ssh":
            guard
                let domain = profile.domain,
                !domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let publicKey = profile.publicKey,
                !publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                completionHandler(providerError(code: 4, message: "The DNSTT profile is missing its domain or public key."))
                return
            }

            let resolver = resolverSocketAddress(profile.dnsResolver)
            let startedHandle: EtuzaDnsttHandle = resolver.withCString { resolverPointer in
                domain.withCString { domainPointer in
                    publicKey.withCString { keyPointer in
                        EtuzaDnsttStart(resolverPointer, domainPointer, keyPointer, 2222)
                    }
                }
            }
            guard startedHandle != 0 else {
                let errorPointer = EtuzaDnsttCopyLastError()
                let detail = errorPointer.map { String(cString: $0) } ?? "Unknown DNSTT startup error."
                if let errorPointer {
                    EtuzaDnsttFreeCString(errorPointer)
                }
                completionHandler(providerError(code: 5, message: "Could not start the in-process DNSTT client: \(detail)"))
                return
            }
            dnsttHandle = startedHandle
            handle = sshUsername.withCString { usernamePointer in
                sshPassword.withCString { passwordPointer in
                    fingerprint.withCString { fingerprintPointer in
                        etuza_ios_engine_start_ssh(
                            2222,
                            usernamePointer,
                            passwordPointer,
                            fingerprintPointer,
                            UInt16(mtu),
                            0
                        )
                    }
                }
            }

        case "slipstream_ssh":
            guard let domain = profile.domain,
                  !domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                completionHandler(providerError(code: 6, message: "The Slipstream profile is missing its DNS domain."))
                return
            }
            let (resolverHost, resolverPort) = resolverEndpoint(profile.dnsResolver)
            guard (1...Int(UInt16.max)).contains(profile.slipstreamKeepAliveInterval) else {
                completionHandler(providerError(code: 7, message: "Slipstream keep-alive must be between 1 and 65535 milliseconds."))
                return
            }
            let keepAlive = UInt16(profile.slipstreamKeepAliveInterval)
            guard !resolverHost.isEmpty else {
                completionHandler(providerError(code: 7, message: "The Slipstream DNS resolver or keepalive configuration is invalid."))
                return
            }
            let congestion = (profile.slipstreamCongestionControl ?? "auto").lowercased()
            let authoritative: UInt8 = profile.authoritativeMode ? 1 : 0
            handle = resolverHost.withCString { resolverPointer in
                domain.withCString { domainPointer in
                    congestion.withCString { congestionPointer in
                        sshUsername.withCString { usernamePointer in
                            sshPassword.withCString { passwordPointer in
                                fingerprint.withCString { fingerprintPointer in
                                    etuza_ios_engine_start_slipstream(
                                        resolverPointer,
                                        resolverPort,
                                        domainPointer,
                                        keepAlive,
                                        congestionPointer,
                                        authoritative,
                                        usernamePointer,
                                        passwordPointer,
                                        fingerprintPointer,
                                        UInt16(mtu)
                                    )
                                }
                            }
                        }
                    }
                }
            }

        default:
            completionHandler(providerError(code: 2, message: "Unsupported ETUZA tunnel protocol."))
            return
        }

        guard let handle else {
            stopEngine()
            completionHandler(providerError(
                code: 4,
                message: "The in-process SSH/SOCKS5 and shared ETUZA packet engine could not start. Check the DNSTT server, SSH credentials and verified host-key fingerprint."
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
        if underlayDNS.contains(".") {
            ipv4.excludedRoutes = [
                NEIPv4Route(destinationAddress: underlayDNS, subnetMask: "255.255.255.255")
            ]
        }
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(
            addresses: ["fd00:6574:757a::2"],
            networkPrefixLengths: [64]
        )
        ipv6.includedRoutes = [NEIPv6Route.default()]
        if underlayDNS.contains(":") {
            ipv6.excludedRoutes = [
                NEIPv6Route(destinationAddress: underlayDNS, networkPrefixLength: 128)
            ]
        }
        settings.ipv6Settings = ipv6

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
        if let handle = engine {
            engine = nil
            etuza_ios_engine_stop(handle)
        }
        if dnsttHandle != 0 {
            EtuzaDnsttStop(dnsttHandle)
            dnsttHandle = 0
        }
    }

    private func resolverEndpoint(_ rawValue: String?) -> (host: String, port: UInt16) {
        var value = (rawValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("udp://") {
            value = String(value.dropFirst(6))
        }
        if value.hasPrefix("["), let closing = value.firstIndex(of: "]") {
            let host = String(value[value.index(after: value.startIndex)..<closing])
            let suffix = value[value.index(after: closing)...]
            if suffix.hasPrefix(":"), let port = UInt16(suffix.dropFirst()), port > 0 {
                return (host, port)
            }
            return (host, 53)
        }
        if value.filter({ $0 == ":" }).count == 1,
           let separator = value.lastIndex(of: ":"),
           let port = UInt16(value[value.index(after: separator)...]),
           port > 0 {
            return (String(value[..<separator]), port)
        }
        return (value, 53)
    }

    private func validatedResolverIPAddress(_ rawValue: String?) throws -> String {
        let value = resolverEndpoint(rawValue).host

        var ipv4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return value
        }
        var ipv6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return value
        }
        throw providerError(
            code: 7,
            message: "The DNS resolver must be a valid IPv4 or IPv6 address. Set an IP address in the ETUZA server profile; hostname fallback is disabled to avoid DNS routing leaks."
        )
    }

    private func systemDNSResolver(avoiding underlay: String) -> String {
        let candidates: [String]
        if underlay.contains(":") {
            candidates = [
                "2606:4700:4700::1111",
                "2001:4860:4860::8888",
                "2620:fe::fe"
            ]
        } else {
            candidates = ["1.1.1.1", "8.8.8.8", "9.9.9.9"]
        }
        return candidates.first { $0 != underlay } ?? candidates[0]
    }

    private func resolverSocketAddress(_ rawValue: String?) -> String {
        let endpoint = resolverEndpoint(rawValue)
        let host = endpoint.host.contains(":") ? "[\(endpoint.host)]" : endpoint.host
        return "\(host):\(endpoint.port)"
    }

    private func providerError(code: Int, message: String) -> NSError {
        NSError(
            domain: "ETUZAPacketTunnel",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

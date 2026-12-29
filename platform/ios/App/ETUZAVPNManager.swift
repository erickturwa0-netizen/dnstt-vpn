import Foundation
import NetworkExtension
import Combine

/// Persists and reads the iOS Packet Tunnel VPN configuration.
///
/// This installs only the Network Extension configuration. It deliberately
/// does not start the tunnel until the matching in-extension transport service
/// (DNSTT + SSH or Slipstream + SSH) has passed its SOCKS5 readiness check.
@MainActor
final class ETUZAVPNManager: ObservableObject {
    static let providerBundleIdentifier = "com.etuza.tunnelplus.ios.PacketTunnel"

    @Published private(set) var statusMessage = "VPN profile has not been added to iOS Settings."
    @Published private(set) var isConfiguring = false
    @Published private(set) var installedProfileID: String?
    @Published private(set) var tunnelStatus: NEVPNStatus = .invalid

    private var manager: NETunnelProviderManager?

    func refreshStatus() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first {
                guard let proto = $0.protocolConfiguration as? NETunnelProviderProtocol else {
                    return false
                }
                return proto.providerBundleIdentifier == Self.providerBundleIdentifier
            }

            guard let manager else {
                installedProfileID = nil
                tunnelStatus = .invalid
                statusMessage = "VPN profile has not been added to iOS Settings."
                return
            }

            let proto = manager.protocolConfiguration as? NETunnelProviderProtocol
            installedProfileID = proto?.providerConfiguration?["profile_id"] as? String
            tunnelStatus = manager.connection.status
            statusMessage = statusDescription(for: tunnelStatus)
        } catch {
            statusMessage = "Could not read iOS VPN settings: \(error.localizedDescription)"
        }
    }

    func installConfiguration(for profile: ETUZAServerProfile) async {
        guard !isConfiguring else { return }
        isConfiguring = true
        defer { isConfiguring = false }

        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let existing = managers.first {
                guard let proto = $0.protocolConfiguration as? NETunnelProviderProtocol else {
                    return false
                }
                return proto.providerBundleIdentifier == Self.providerBundleIdentifier
            }

            let manager = existing ?? NETunnelProviderManager()
            let tunnelProtocol = NETunnelProviderProtocol()
            tunnelProtocol.providerBundleIdentifier = Self.providerBundleIdentifier
            tunnelProtocol.serverAddress = profile.name

            // Never put SSH or SOCKS passwords in Network Extension preferences.
            // The extension is not allowed to start until native transport is ready.
            tunnelProtocol.providerConfiguration = [
                "profile_id": profile.id as NSString,
                "protocol": profile.tunnelType as NSString,
                "transport_ready": NSNumber(value: false),
                "proxy_host": "127.0.0.1" as NSString,
                "proxy_port": NSNumber(value: 10880),
                "mtu": NSNumber(value: 1400)
            ]

            manager.protocolConfiguration = tunnelProtocol
            manager.localizedDescription = "ETUZA Tunnel Plus — \(profile.name)"
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()

            self.manager = manager
            installedProfileID = profile.id
            tunnelStatus = manager.connection.status
            statusMessage = "iOS VPN profile saved for \(profile.name). Transport is not ready; VPN connection remains disabled."
        } catch {
            statusMessage = "Could not save iOS VPN profile: \(error.localizedDescription)"
        }
    }

    func removeConfiguration() async {
        guard let manager else { return }
        do {
            try await manager.removeFromPreferences()
            self.manager = nil
            installedProfileID = nil
            tunnelStatus = .invalid
            statusMessage = "ETUZA VPN profile removed from iOS Settings."
        } catch {
            statusMessage = "Could not remove iOS VPN profile: \(error.localizedDescription)"
        }
    }

    private func statusDescription(for status: NEVPNStatus) -> String {
        switch status {
        case .invalid:
            return "VPN profile has not been added to iOS Settings."
        case .disconnected:
            return "VPN profile is installed and disconnected."
        case .connecting:
            return "iOS is connecting the Packet Tunnel extension."
        case .connected:
            return "iOS reports the Packet Tunnel extension as connected. Traffic tests are still required."
        case .reasserting:
            return "iOS is re-establishing the Packet Tunnel connection."
        case .disconnecting:
            return "iOS is disconnecting the Packet Tunnel extension."
        @unknown default:
            return "iOS VPN status is unavailable."
        }
    }
}

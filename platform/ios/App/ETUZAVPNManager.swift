import Foundation
import NetworkExtension
import Combine

/// Owns the containing app's saved Network Extension configuration and status.
@MainActor
final class ETUZAVPNManager: ObservableObject {
    static let providerBundleIdentifier = "com.etuza.tunnelplus.ios.PacketTunnel"

    @Published private(set) var statusMessage = "VPN profile has not been added to iOS Settings."
    @Published private(set) var isConfiguring = false
    @Published private(set) var isStarting = false
    @Published private(set) var installedProfileID: String?
    @Published private(set) var tunnelStatus: NEVPNStatus = .invalid

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    init() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshStatus()
            }
        }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    var isConnected: Bool {
        tunnelStatus == .connected || tunnelStatus == .connecting || tunnelStatus == .reasserting
    }

    var canStart: Bool {
        manager != nil &&
        installedProfileID != nil &&
        !isConfiguring &&
        !isStarting &&
        tunnelStatus != .connected &&
        tunnelStatus != .connecting &&
        tunnelStatus != .reasserting &&
        tunnelStatus != .disconnecting
    }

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

        guard profile.enabled,
              profile.tunnelType == "dnstt_ssh" || profile.tunnelType == "slipstream_ssh",
              (profile.tunnelType != "slipstream_ssh" || (profile.slipstreamConnectionMethod ?? "ssh").lowercased() == "ssh"),
              (profile.tunnelType != "slipstream_ssh" || (1...Int(UInt16.max)).contains(profile.slipstreamKeepAliveInterval)),
              (profile.tunnelType != "slipstream_ssh" || ["auto", "bbr", "dcubic"].contains((profile.slipstreamCongestionControl ?? "auto").lowercased())),
              let username = profile.sshUsername, !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let password = profile.sshPassword, !password.isEmpty,
              let fingerprint = profile.sshHostFingerprint,
              fingerprint.range(of: #"^SHA256:[A-Za-z0-9+/]{43}=?$"#, options: .regularExpression) != nil,
              let domain = profile.domain, !domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profile.dnsResolver?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        else {
            statusMessage = "This server profile is incomplete or unsupported. It needs an enabled DNSTT/SSH or Slipstream+SSH mode, valid DNS resolver/domain, SSH credentials, a verified SHA256 SSH host-key fingerprint and valid Slipstream settings."
            return
        }

        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let existing = managers.first {
                guard let proto = $0.protocolConfiguration as? NETunnelProviderProtocol else {
                    return false
                }
                return proto.providerBundleIdentifier == Self.providerBundleIdentifier
            }

            let manager = existing ?? NETunnelProviderManager()
            if manager.connection.status != .invalid &&
                manager.connection.status != .disconnected &&
                installedProfileID != profile.id {
                statusMessage = "Disconnect ETUZA VPN before changing to another server profile."
                return
            }
            let tunnelProtocol = NETunnelProviderProtocol()
            tunnelProtocol.providerBundleIdentifier = Self.providerBundleIdentifier
            tunnelProtocol.serverAddress = profile.host

            // The extension loads credentials from the shared Keychain using this ID.
            // SSH passwords and SOCKS credentials are never copied into preferences.
            tunnelProtocol.providerConfiguration = [
                "profile_id": profile.id as NSString,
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
            statusMessage = "VPN profile saved for \(profile.name). Press CONNECT to start its in-process DNSTT/SSH or Slipstream/SSH transport."
        } catch {
            statusMessage = "Could not save iOS VPN profile: \(error.localizedDescription)"
        }
    }

    func connect() {
        guard canStart, let manager else { return }
        isStarting = true
        do {
            try manager.connection.startVPNTunnel()
            tunnelStatus = manager.connection.status
            statusMessage = "iOS accepted the connection request. Starting the DNS tunnel, SSH and packet engine..."
        } catch {
            statusMessage = "Could not start ETUZA VPN: \(error.localizedDescription)"
            isStarting = false
            return
        }

        Task {
            // Keep the screen current while the OS starts the extension.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(500))
                await refreshStatus()
                if tunnelStatus != .connecting { break }
            }
            isStarting = false
        }
    }

    func disconnect() {
        guard let manager else { return }
        manager.connection.stopVPNTunnel()
        statusMessage = "Disconnect requested. iOS is stopping the Packet Tunnel and restoring network settings..."
    }

    func removeConfiguration() async {
        guard let manager else { return }
        guard manager.connection.status == .disconnected || manager.connection.status == .invalid else {
            statusMessage = "Disconnect ETUZA VPN before removing its iOS profile."
            return
        }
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
            return "iOS is starting ETUZA Packet Tunnel."
        case .connected:
            return "ETUZA Packet Tunnel reports connected. Verify real traffic on the iPhone/iPad."
        case .reasserting:
            return "ETUZA is re-establishing the tunnel."
        case .disconnecting:
            return "ETUZA is disconnecting and restoring the previous network settings."
        @unknown default:
            return "iOS VPN status is unavailable."
        }
    }
}

import Foundation

struct ETUZAServerProfile: Codable, Identifiable {
    let id: String
    let name: String
    let tunnelType: String
    let host: String
    let port: Int
    let sshPort: Int
    let domain: String?
    let publicKey: String?
    let sshHostFingerprint: String?
    let dnsTransport: String
    let dnsResolver: String?
    let sshUsername: String?
    let sshPassword: String?
    let slipstreamConnectionMethod: String?
    let slipstreamSocksUsername: String?
    let slipstreamSocksPassword: String?
    let enabled: Bool
    let accessCodeRequired: Bool
    let authoritativeMode: Bool
    let autoTune: Bool
    let slipstreamKeepAliveInterval: Int
    let slipstreamIdleTimeoutSeconds: Int
    let slipstreamCongestionControl: String?
    let slipstreamGso: Bool
    let accessGraceSeconds: Int

    var tunnelLabel: String {
        tunnelType == "slipstream_ssh" ? "Slipstream + SSH" : "DNSTT + SSH"
    }

    var sshEndpoint: String {
        "\(host):\(sshPort == 0 ? 22 : sshPort)"
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, domain, enabled
        case tunnelType = "tunnel_type"
        case sshPort = "ssh_port"
        case publicKey = "public_key"
        case sshHostFingerprint = "ssh_host_fingerprint"
        case dnsTransport = "dns_transport"
        case dnsResolver = "dns_resolver"
        case sshUsername = "ssh_username"
        case sshPassword = "ssh_password"
        case slipstreamConnectionMethod = "slipstream_connection_method"
        case slipstreamSocksUsername = "slipstream_socks_username"
        case slipstreamSocksPassword = "slipstream_socks_password"
        case accessCodeRequired = "access_code_required"
        case authoritativeMode = "authoritative_mode"
        case autoTune = "auto_tune"
        case slipstreamKeepAliveInterval = "slipstream_keep_alive_interval"
        case slipstreamIdleTimeoutSeconds = "slipstream_idle_timeout_seconds"
        case slipstreamCongestionControl = "slipstream_congestion_control"
        case slipstreamGso = "slipstream_gso"
        case accessGraceSeconds = "access_grace_seconds"
    }
}

//! Platform-neutral types shared by ETUZA Tunnel Plus platform adapters.
//!
//! This crate deliberately keeps operating-system TUN implementations in
//! separate modules. Android JNI and native Windows/Linux/macOS/iOS adapters
//! remain responsible for acquiring and owning their native packet interfaces.

pub mod device;
pub mod packet;
pub mod packet_engine;
#[cfg(target_os = "linux")]
pub mod linux_tun;
#[cfg(target_os = "macos")]
pub mod macos_tun;
pub mod profile;
pub mod socks5;
pub use socks5::socks5_connect;

use std::fmt;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TunnelProtocol {
    #[serde(rename = "dnstt_ssh")]
    DnsttSsh,
    #[serde(rename = "slipstream_ssh")]
    SlipstreamSsh,
}

impl TunnelProtocol {
    pub fn parse(value: &str) -> Result<Self, ConfigError> {
        match value {
            "dnstt_ssh" => Ok(Self::DnsttSsh),
            "slipstream_ssh" => Ok(Self::SlipstreamSsh),
            other => Err(ConfigError::UnsupportedProtocol(other.to_owned())),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::DnsttSsh => "dnstt_ssh",
            Self::SlipstreamSsh => "slipstream_ssh",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TunnelConfig {
    pub protocol: TunnelProtocol,
    pub local_socks5_host: String,
    pub local_socks5_port: u16,
    pub mtu: u16,
    pub dns_over_https: bool,
}

impl TunnelConfig {
    pub fn validate(&self) -> Result<(), ConfigError> {
        let host = self.local_socks5_host.trim();
        if host.is_empty() {
            return Err(ConfigError::EmptyProxyHost);
        }
        if self.local_socks5_port == 0 {
            return Err(ConfigError::InvalidProxyPort);
        }
        if !(576..=1500).contains(&self.mtu) {
            return Err(ConfigError::InvalidMtu(self.mtu));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConfigError {
    EmptyProxyHost,
    InvalidProxyPort,
    InvalidMtu(u16),
    UnsupportedProtocol(String),
}

impl fmt::Display for ConfigError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyProxyHost => write!(f, "Local SOCKS5 host is empty"),
            Self::InvalidProxyPort => write!(f, "Local SOCKS5 port must be between 1 and 65535"),
            Self::InvalidMtu(mtu) => write!(f, "MTU {mtu} is outside the supported range 576..=1500"),
            Self::UnsupportedProtocol(protocol) => write!(f, "Unsupported tunnel protocol: {protocol}"),
        }
    }
}

impl std::error::Error for ConfigError {}

#[cfg(test)]
mod tests {
    use super::*;

    fn config() -> TunnelConfig {
        TunnelConfig {
            protocol: TunnelProtocol::DnsttSsh,
            local_socks5_host: "127.0.0.1".into(),
            local_socks5_port: 1080,
            mtu: 1400,
            dns_over_https: false,
        }
    }

    #[test]
    fn accepts_supported_local_proxy_configuration() {
        assert!(config().validate().is_ok());
    }

    #[test]
    fn rejects_empty_proxy_host() {
        let mut value = config();
        value.local_socks5_host = "  ".into();
        assert_eq!(value.validate(), Err(ConfigError::EmptyProxyHost));
    }

    #[test]
    fn rejects_zero_proxy_port() {
        let mut value = config();
        value.local_socks5_port = 0;
        assert_eq!(value.validate(), Err(ConfigError::InvalidProxyPort));
    }

    #[test]
    fn rejects_mtu_outside_supported_range() {
        let mut value = config();
        value.mtu = 1501;
        assert_eq!(value.validate(), Err(ConfigError::InvalidMtu(1501)));
    }

    #[test]
    fn parses_only_the_two_supported_tunnel_modes() {
        assert_eq!(TunnelProtocol::parse("dnstt_ssh"), Ok(TunnelProtocol::DnsttSsh));
        assert_eq!(TunnelProtocol::parse("slipstream_ssh"), Ok(TunnelProtocol::SlipstreamSsh));
        assert!(TunnelProtocol::parse("slowdns_vless").is_err());
    }
}

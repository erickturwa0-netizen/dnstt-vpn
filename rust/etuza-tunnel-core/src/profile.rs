//! Versioned, platform-neutral ETUZA custom profile file format.
//!
//! Secrets are accepted during import for compatibility, but never written
//! back to disk or exported by this module.

use crate::TunnelProtocol;
use serde::{Deserialize, Serialize};
use std::net::IpAddr;

const MAX_PROFILE_BYTES: usize = 64 * 1024;
const FORMAT_NAME: &str = "etuza";
const FORMAT_VERSION: u16 = 1;

fn default_udp() -> String { "udp".to_owned() }
fn default_dns_query_size() -> u16 { 100 }
fn default_true() -> bool { true }
fn default_ssh_port() -> u16 { 22 }
fn default_auth_mode() -> String { "password".to_owned() }
fn default_keep_alive() -> u32 { 5_000 }
fn default_congestion() -> String { "auto".to_owned() }
fn default_connection_method() -> String { "ssh".to_owned() }
fn default_mtu() -> u16 { 1_400 }

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EtuzaProfileFile {
    pub format: String,
    pub version: u16,
    pub profile: EtuzaProfile,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EtuzaProfile {
    pub name: String,
    pub protocol: TunnelProtocol,
    pub tunnel: TunnelEndpoint,
    pub resolver: ResolverEndpoint,
    pub ssh: SshEndpoint,
    #[serde(default)]
    pub slipstream: SlipstreamSettings,
    #[serde(default)]
    pub network: NetworkSettings,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TunnelEndpoint {
    pub domain: String,
    #[serde(default)]
    pub public_key: String,
    #[serde(default = "default_udp")]
    pub transport: String,
    #[serde(default = "default_dns_query_size")]
    pub dns_query_size: u16,
    #[serde(default = "default_true")]
    pub authoritative_mode: bool,
    #[serde(default = "default_true")]
    pub auto_tune: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ResolverEndpoint {
    pub host: String,
    pub port: u16,
    #[serde(default = "default_udp")]
    pub transport: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SshEndpoint {
    pub host: String,
    #[serde(default = "default_ssh_port")]
    pub port: u16,
    #[serde(default)]
    pub username: String,
    #[serde(default = "default_auth_mode")]
    pub auth_mode: String,
    /// Runtime-only secret. It is deliberately omitted by serialization.
    #[serde(default, skip_serializing)]
    pub password: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct SlipstreamSettings {
    pub keep_alive_interval_ms: u32,
    pub congestion_control: String,
    pub gso: bool,
    pub connection_method: String,
    pub socks_username: String,
    /// Runtime-only secret. It is deliberately omitted by serialization.
    #[serde(skip_serializing)]
    pub socks_password: Option<String>,
}

impl Default for SlipstreamSettings {
    fn default() -> Self {
        Self {
            keep_alive_interval_ms: default_keep_alive(),
            congestion_control: default_congestion(),
            gso: false,
            connection_method: default_connection_method(),
            socks_username: String::new(),
            socks_password: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct NetworkSettings {
    pub mtu: u16,
}

impl Default for NetworkSettings {
    fn default() -> Self {
        Self { mtu: default_mtu() }
    }
}

impl EtuzaProfileFile {
    /// Parse and validate a UTF-8 .etuza JSON profile.
    pub fn parse_json(source: &str) -> Result<Self, String> {
        if source.len() > MAX_PROFILE_BYTES {
            return Err("ETUZA profile is larger than 64 KiB".to_owned());
        }
        let profile: Self = serde_json::from_str(source)
            .map_err(|error| format!("Invalid ETUZA profile JSON: {error}"))?;
        profile.validate()?;
        Ok(profile)
    }

    /// Serialize a validated profile without SSH or SOCKS passwords.
    pub fn to_json(&self) -> Result<String, String> {
        self.validate()?;
        serde_json::to_string_pretty(self)
            .map_err(|error| format!("Could not encode ETUZA profile: {error}"))
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.format != FORMAT_NAME {
            return Err(format!("Unsupported profile format: {}", self.format));
        }
        if self.version != FORMAT_VERSION {
            return Err(format!("Unsupported ETUZA profile version: {}", self.version));
        }

        let profile = &self.profile;
        if profile.name.trim().is_empty() || profile.name.trim().len() > 80 {
            return Err("Profile name must contain 1 to 80 characters".to_owned());
        }
        if !valid_host(&profile.tunnel.domain) {
            return Err("Tunnel domain is invalid".to_owned());
        }
        if profile.tunnel.transport != "udp" {
            return Err("Only UDP DNS transport is supported by this profile version".to_owned());
        }
        if !(64..=4096).contains(&profile.tunnel.dns_query_size) {
            return Err("DNS query size must be between 64 and 4096".to_owned());
        }
        if profile.protocol == TunnelProtocol::DnsttSsh && profile.tunnel.public_key.trim().is_empty() {
            return Err("DNSTT profiles require a public key".to_owned());
        }

        if !valid_host(&profile.resolver.host) || profile.resolver.port != 53 || profile.resolver.transport != "udp" {
            return Err("Resolver must be a valid host using UDP port 53".to_owned());
        }
        if !valid_host(&profile.ssh.host) || profile.ssh.port == 0 {
            return Err("SSH server host or port is invalid".to_owned());
        }
        if profile.ssh.auth_mode != "password" {
            return Err("Only SSH password authentication is supported by this profile version".to_owned());
        }

        let slipstream = &profile.slipstream;
        if !(500..=60_000).contains(&slipstream.keep_alive_interval_ms) {
            return Err("Slipstream keep-alive must be between 500 and 60000 ms".to_owned());
        }
        if !["auto", "bbr", "cubic"].contains(&slipstream.congestion_control.as_str()) {
            return Err("Unsupported Slipstream congestion-control mode".to_owned());
        }
        if !["ssh", "socks"].contains(&slipstream.connection_method.as_str()) {
            return Err("Slipstream connection method must be ssh or socks".to_owned());
        }
        if profile.protocol == TunnelProtocol::DnsttSsh || slipstream.connection_method == "ssh" {
            if profile.ssh.username.trim().is_empty() {
                return Err("SSH username is required for this connection method".to_owned());
            }
        }
        let has_socks_user = !slipstream.socks_username.is_empty();
        let has_socks_password = slipstream.socks_password.as_ref().is_some_and(|value| !value.is_empty());
        // Shared profile files intentionally omit passwords. A SOCKS username
        // may therefore be present without its device-local password; reject
        // only the unsafe inverse (a password without a username).
        if has_socks_password && !has_socks_user {
            return Err("Slipstream SOCKS password requires a username".to_owned());
        }
        if slipstream.socks_username.len() > 255
            || slipstream.socks_password.as_ref().is_some_and(|value| value.len() > 255)
        {
            return Err("Slipstream SOCKS credentials are too long".to_owned());
        }

        if !(576..=1500).contains(&profile.network.mtu) {
            return Err("MTU must be between 576 and 1500".to_owned());
        }
        Ok(())
    }
}

fn valid_host(value: &str) -> bool {
    let host = value.trim();
    if host.is_empty()
        || host.len() > 253
        || host.contains("://")
        || host.chars().any(|ch| ch.is_whitespace() || matches!(ch, '/' | '\\' | '@' | '?' | '#'))
    {
        return false;
    }
    if host.parse::<IpAddr>().is_ok() {
        return true;
    }
    let normalized = host.strip_suffix('.').unwrap_or(host);
    !normalized.is_empty()
        && normalized.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && label.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
                && label.as_bytes().last().is_some_and(u8::is_ascii_alphanumeric)
                && label.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(protocol: &str) -> String {
        format!(r#"{{
          "format":"etuza",
          "version":1,
          "profile":{{
            "name":"Test profile",
            "protocol":"{protocol}",
            "tunnel":{{
              "domain":"tunnel.example.com",
              "public_key":"sample-public-key",
              "transport":"udp",
              "dns_query_size":100,
              "authoritative_mode":true,
              "auto_tune":true
            }},
            "resolver":{{"host":"8.8.8.8","port":53,"transport":"udp"}},
            "ssh":{{"host":"ssh.example.com","port":22,"username":"test-user","auth_mode":"password"}},
            "slipstream":{{
              "keep_alive_interval_ms":5000,
              "congestion_control":"auto",
              "gso":false,
              "connection_method":"ssh",
              "socks_username":""
            }},
            "network":{{"mtu":1400}}
          }}
        }}"#)
    }

    #[test]
    fn imports_and_exports_dnstt_profile() {
        let parsed = EtuzaProfileFile::parse_json(&sample("dnstt_ssh")).unwrap();
        assert_eq!(parsed.profile.protocol, TunnelProtocol::DnsttSsh);
        assert_eq!(parsed.profile.ssh.port, 22);
        assert!(parsed.to_json().unwrap().contains("\"format\": \"etuza\""));
    }

    #[test]
    fn imports_slipstream_profile() {
        let parsed = EtuzaProfileFile::parse_json(&sample("slipstream_ssh")).unwrap();
        assert_eq!(parsed.profile.protocol, TunnelProtocol::SlipstreamSsh);
    }

    #[test]
    fn rejects_unimplemented_protocols_and_old_schema_versions() {
        assert!(EtuzaProfileFile::parse_json(&sample("slowdns_vless")).is_err());
        let old_version = sample("dnstt_ssh").replace("\"version\":1", "\"version\":2");
        assert!(EtuzaProfileFile::parse_json(&old_version).is_err());
    }

    #[test]
    fn never_exports_ssh_or_socks_passwords() {
        let source = sample("slipstream_ssh")
            .replace("\"username\":\"test-user\"", "\"username\":\"test-user\",\"password\":\"ssh-secret\"")
            .replace("\"socks_username\":\"\"", "\"socks_username\":\"test-socks\",\"socks_password\":\"socks-secret\"");
        let parsed = EtuzaProfileFile::parse_json(&source).unwrap();
        let exported = parsed.to_json().unwrap();
        assert!(!exported.contains("ssh-secret"));
        assert!(!exported.contains("socks-secret"));
        assert!(!exported.contains("\"password\":"));
        assert!(!exported.contains("\"socks_password\":"));
    }

    #[test]
    fn rejects_non_udp_or_non_53_resolver() {
        let invalid = sample("dnstt_ssh").replace("\"port\":53", "\"port\":5353");
        assert!(EtuzaProfileFile::parse_json(&invalid).is_err());
    }

    #[test]
    fn rejects_dnstt_without_public_key() {
        let invalid = sample("dnstt_ssh").replace("\"public_key\":\"sample-public-key\"", "\"public_key\":\"\"");
        assert!(EtuzaProfileFile::parse_json(&invalid).is_err());
    }
}

//! End-to-end desktop tunnel session: DNS underlay -> SSH -> SOCKS5 -> TUN packet engine.
//!
//! This manages data-plane lifecycle only. Platform route/DNS changes are a
//! separate transaction and must be applied only after start() succeeds.

use crate::{
    process::{OuterTunnelConfig, OuterTunnelProcess},
    SshSocksTransport, SshTransportConfig,
};
use etuza_tunnel_core::{
    device::PacketDevice,
    packet_engine::{run_packet_engine, PacketEngineConfig, PacketEngineStats},
    TunnelProtocol,
};
use std::{net::SocketAddr, sync::Arc, time::Duration};
use tokio::{sync::oneshot, task::JoinHandle};

#[derive(Debug, Clone, Default)]
pub struct DesktopTunnelProfile {
    pub tunnel_type: String,
    pub domain: Option<String>,
    pub public_key: Option<String>,
    pub ssh_host_fingerprint: Option<String>,
    pub dns_resolver: Option<String>,
    pub ssh_username: Option<String>,
    pub ssh_password: Option<String>,
    pub slipstream_connection_method: Option<String>,
    pub authoritative_mode: bool,
    pub slipstream_keep_alive_interval_ms: u32,
    pub slipstream_congestion_control: Option<String>,
}

#[derive(Debug, Clone)]
pub struct DesktopTunnelConfig {
    pub outer: OuterTunnelConfig,
    pub ssh_username: String,
    pub ssh_password: String,
    pub ssh_host_fingerprint: String,
    pub socks_bind: SocketAddr,
    pub mtu: u16,
    pub keepalive_interval: Duration,
}


/// Validate the website's millisecond setting against Slipstream's u16 CLI field.
/// The upstream client converts milliseconds to its internal microsecond clock.
pub fn slipstream_keepalive_milliseconds(milliseconds: u32) -> Result<u16, String> {
    u16::try_from(milliseconds.max(1))
        .map_err(|_| "Slipstream keepalive interval must be between 1 and 65535 milliseconds.".to_owned())
}

impl DesktopTunnelConfig {
    /// Build a transport configuration from a profile already loaded from the
    /// native credential vault. Host-key pinning is optional for compatibility.
    pub fn from_profile(
        profile: &DesktopTunnelProfile,
        resource_directory: &std::path::Path,
    ) -> Result<(Self, TunnelProtocol), String> {
        if profile.tunnel_type == "slipstream_ssh"
            && profile.slipstream_connection_method.as_deref().unwrap_or("ssh") != "ssh"
        {
            return Err("This desktop transport currently supports Slipstream + SSH, not the separate raw-SOCKS-over-Slipstream profile mode.".to_owned());
        }
        let resolver_value = profile.dns_resolver.as_deref()
            .filter(|value| !value.trim().is_empty())
            .ok_or_else(|| "The selected server profile has no DNS resolver.".to_owned())?
            .trim()
            .to_owned();
        let resolver = resolver_value
            .strip_prefix("udp://")
            .or_else(|| resolver_value.strip_prefix("UDP://"))
            .unwrap_or(&resolver_value)
            .to_owned();
        let domain = profile.domain.as_deref()
            .filter(|value| !value.trim().is_empty())
            .ok_or_else(|| "The selected server profile has no DNS tunnel domain.".to_owned())?
            .trim()
            .to_owned();
        // Legacy server profiles do not contain a host-key fingerprint.
        // Preserve the established SSH username/password authentication flow;
        // pinning is applied only when the website profile explicitly provides one.
        let fingerprint = profile.ssh_host_fingerprint.as_deref()
            .filter(|value| !value.trim().is_empty())
            .map(|value| value.trim().to_owned())
            .unwrap_or_default();
        let username = profile.ssh_username.as_deref()
            .filter(|value| !value.trim().is_empty())
            .ok_or_else(|| "SSH username is missing from this server profile.".to_owned())?
            .to_owned();
        let password = profile.ssh_password.as_deref()
            .filter(|value| !value.is_empty())
            .ok_or_else(|| "SSH password is missing from this server profile.".to_owned())?
            .to_owned();

        let (protocol, underlay_kind, local_port, binary_name) = match profile.tunnel_type.as_str() {
            "dnstt_ssh" => {
                let public_key = profile.public_key.as_deref()
                    .filter(|value| !value.trim().is_empty())
                    .ok_or_else(|| "DNSTT public key is missing from this server profile.".to_owned())?
                    .trim()
                    .to_owned();
                (
                    TunnelProtocol::DnsttSsh,
                    crate::process::OuterTunnelKind::Dnstt {
                        resolver: resolver.clone(),
                        public_key_hex: public_key,
                        domain,
                    },
                    2222,
                    if cfg!(target_os = "windows") { "dnstt-client.exe" } else { "dnstt-client" },
                )
            }
            "slipstream_ssh" => {
                // Website and upstream Slipstream CLI both use milliseconds.
                let keepalive_ms = slipstream_keepalive_milliseconds(profile.slipstream_keep_alive_interval_ms)?;
                (
                    TunnelProtocol::SlipstreamSsh,
                    crate::process::OuterTunnelKind::Slipstream {
                        resolver: resolver.clone(),
                        domain,
                        authoritative: profile.authoritative_mode,
                        keepalive_interval_ms: keepalive_ms,
                        congestion_control: profile.slipstream_congestion_control.clone().unwrap_or_else(|| "auto".to_owned()),
                    },
                    2223,
                    if cfg!(target_os = "windows") { "slipstream-client.exe" } else { "slipstream-client" },
                )
            }
            _ => return Err(format!("Unsupported ETUZA tunnel type: {}", profile.tunnel_type)),
        };
        let binary_path = resource_directory.join("binaries").join(binary_name);
        let config = Self {
            outer: OuterTunnelConfig {
                binary_path,
                local_listen_host: "127.0.0.1".to_owned(),
                local_listen_port: local_port,
                kind: underlay_kind,
            },
            ssh_username: username,
            ssh_password: password,
            ssh_host_fingerprint: fingerprint,
            socks_bind: "127.0.0.1:10880".parse()
                .map_err(|error| format!("Invalid local SOCKS5 endpoint: {error}"))?,
            mtu: 1400,
            keepalive_interval: Duration::from_secs(20),
        };
        Ok((config, protocol))
    }
}

pub struct DesktopTunnelSession<D: PacketDevice + 'static> {
    outer: Option<OuterTunnelProcess>,
    ssh_socks: Option<SshSocksTransport>,
    shutdown: Option<oneshot::Sender<()>>,
    packet_engine: Option<JoinHandle<Result<(), String>>>,
    stats: Arc<PacketEngineStats>,
    _device: Arc<D>,
}

impl<D: PacketDevice + 'static> DesktopTunnelSession<D> {
    /// Start all transport layers and the packet engine, but do not install
    /// OS routes. The caller must apply route/DNS settings transactionally only
    /// after this method succeeds.
    pub async fn start(
        config: DesktopTunnelConfig,
        device: Arc<D>,
        protocol: TunnelProtocol,
    ) -> Result<Self, String> {
        if !(576..=1500).contains(&config.mtu) {
            return Err("ETUZA tunnel MTU must be between 576 and 1500.".to_owned());
        }
        match (&protocol, &config.outer.kind) {
            (TunnelProtocol::SlipstreamSsh, crate::process::OuterTunnelKind::Slipstream { .. }) => {}
            (TunnelProtocol::DnsttSsh, crate::process::OuterTunnelKind::Dnstt { .. }) => {}
            (TunnelProtocol::SlipstreamSsh, _) => {
                return Err("Slipstream+SSH profile was paired with a DNSTT underlay.".to_owned());
            }
            (TunnelProtocol::DnsttSsh, _) => {
                return Err("DNSTT+SSH profile was paired with a Slipstream underlay.".to_owned());
            }
        }

        let outer = OuterTunnelProcess::start(config.outer).await?;
        let (underlay_host, underlay_port) = outer.local_tcp_endpoint();
        let ssh_config = SshTransportConfig {
            transport_host: underlay_host.to_owned(),
            transport_port: underlay_port,
            ssh_username: config.ssh_username,
            ssh_password: config.ssh_password,
            expected_host_key_sha256: config.ssh_host_fingerprint,
            socks_bind: config.socks_bind,
            keepalive_interval: config.keepalive_interval,
        };

        let ssh_socks = match SshSocksTransport::connect(ssh_config).await {
            Ok(value) => value,
            Err(error) => {
                let _ = outer.stop().await;
                return Err(error);
            }
        };
        let socks_addr = ssh_socks.local_socks_addr();
        let stats = Arc::new(PacketEngineStats::default());
        let packet_config = PacketEngineConfig {
            protocol,
            proxy_host: socks_addr.ip().to_string(),
            proxy_port: socks_addr.port(),
            mtu: config.mtu,
            slipstream_ssh: protocol == TunnelProtocol::SlipstreamSsh,
        };
        if let Err(error) = packet_config.validate() {
            let _ = ssh_socks.stop().await;
            let _ = outer.stop().await;
            return Err(error);
        }

        let (shutdown_tx, shutdown_rx) = oneshot::channel();
        let engine_stats = stats.clone();
        let engine_device = device.clone();
        let packet_engine = tokio::spawn(async move {
            run_packet_engine(engine_device, packet_config, engine_stats, shutdown_rx).await
        });

        // run_packet_engine initializes synchronously up to its first task
        // waits. Catch an immediate stack/TUN startup error before routes are
        // changed. A still-running handle means the packet loop is live.
        tokio::time::sleep(Duration::from_millis(150)).await;
        if packet_engine.is_finished() {
            let result = packet_engine.await
                .map_err(|error| format!("ETUZA packet engine task failed: {error}"))?;
            let _ = ssh_socks.stop().await;
            let _ = outer.stop().await;
            return Err(result.err().unwrap_or_else(|| "ETUZA packet engine stopped during startup.".to_owned()));
        }

        Ok(Self {
            outer: Some(outer),
            ssh_socks: Some(ssh_socks),
            shutdown: Some(shutdown_tx),
            packet_engine: Some(packet_engine),
            stats,
            _device: device,
        })
    }

    pub fn stats(&self) -> etuza_tunnel_core::packet_engine::PacketEngineStatsSnapshot {
        self.stats.snapshot()
    }

    /// Stop in reverse startup order. The packet worker is joined or aborted
    /// before SSH and the DNS underlay are stopped; host route rollback happens
    /// in the platform command only after this method returns.
    pub async fn stop(mut self) -> Result<(), String> {
        let mut errors = Vec::new();

        if let Some(sender) = self.shutdown.take() {
            let _ = sender.send(());
        }

        if let Some(mut task) = self.packet_engine.take() {
            match tokio::time::timeout(Duration::from_secs(5), &mut task).await {
                Ok(Ok(Ok(()))) => {}
                Ok(Ok(Err(error))) => errors.push(format!("Packet engine: {error}")),
                Ok(Err(error)) => errors.push(format!("Packet engine task join: {error}")),
                Err(_) => {
                    task.abort();
                    let _ = task.await;
                    errors.push("Packet engine did not stop within five seconds and was aborted.".to_owned());
                }
            }
        }

        if let Some(ssh) = self.ssh_socks.take() {
            ssh.stop().await;
        }

        if let Some(outer) = self.outer.take() {
            if let Err(error) = outer.stop().await {
                errors.push(format!("DNS underlay shutdown: {error}"));
            }
        }

        if errors.is_empty() {
            Ok(())
        } else {
            Err(format!("ETUZA transport stopped with warnings: {}", errors.join("; ")))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slipstream_keepalive_milliseconds_are_preserved() {
        assert_eq!(slipstream_keepalive_milliseconds(5000).unwrap(), 5000);
        assert_eq!(slipstream_keepalive_milliseconds(1500).unwrap(), 1500);
        assert_eq!(slipstream_keepalive_milliseconds(1).unwrap(), 1);
        assert_eq!(slipstream_keepalive_milliseconds(0).unwrap(), 1);
    }

    #[test]
    fn rejects_keepalive_values_outside_cli_range() {
        assert!(slipstream_keepalive_milliseconds(65_536).is_err());
    }
}

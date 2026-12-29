//! End-to-end desktop tunnel session: DNS underlay -> pinned SSH -> SOCKS5 -> TUN packet engine.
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

    /// Stop in reverse startup order. Caller must remove routes before or
    /// immediately after this completes, then drop its TUN adapter.
    pub async fn stop(mut self) -> Result<(), String> {
        if let Some(sender) = self.shutdown.take() {
            let _ = sender.send(());
        }
        if let Some(task) = self.packet_engine.take() {
            match tokio::time::timeout(Duration::from_secs(5), task).await {
                Ok(Ok(Ok(()))) => {}
                Ok(Ok(Err(error))) => log::warn!("ETUZA packet engine stopped: {error}"),
                Ok(Err(error)) => log::warn!("ETUZA packet engine task join failed: {error}"),
                Err(_) => log::warn!("ETUZA packet engine did not stop within five seconds"),
            }
        }
        if let Some(ssh) = self.ssh_socks.take() {
            ssh.stop().await;
        }
        if let Some(outer) = self.outer.take() {
            outer.stop().await?;
        }
        Ok(())
    }
}

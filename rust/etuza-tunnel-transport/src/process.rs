//! Managed desktop child processes for the DNS underlay clients.
//!
//! This module is intentionally not compiled for iOS: Network Extension
//! providers cannot launch child processes. iOS must embed the transport
//! clients as native libraries instead.

use std::{
    path::PathBuf,
    process::Stdio,
    time::Duration,
};
use tokio::{
    net::TcpStream,
    process::{Child, Command},
    time::{sleep, Instant},
};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(12);
const STARTUP_POLL: Duration = Duration::from_millis(150);

#[derive(Debug, Clone)]
pub enum OuterTunnelKind {
    Dnstt {
        resolver: String,
        public_key_hex: String,
        domain: String,
    },
    Slipstream {
        resolver: String,
        domain: String,
        authoritative: bool,
        keepalive_interval_seconds: u16,
        congestion_control: String,
    },
}

#[derive(Debug, Clone)]
pub struct OuterTunnelConfig {
    pub binary_path: PathBuf,
    pub local_listen_host: String,
    pub local_listen_port: u16,
    pub kind: OuterTunnelKind,
}

impl OuterTunnelConfig {
    pub fn validate(&self) -> Result<(), String> {
        if self.binary_path.as_os_str().is_empty() {
            return Err("DNS tunnel client executable path is empty.".to_owned());
        }
        if self.local_listen_host.trim().is_empty() || self.local_listen_port == 0 {
            return Err("Local DNS tunnel TCP listener address is invalid.".to_owned());
        }
        match &self.kind {
            OuterTunnelKind::Dnstt {
                resolver,
                public_key_hex,
                domain,
            } => {
                if resolver.trim().is_empty() || domain.trim().is_empty() {
                    return Err("DNSTT resolver and domain are required.".to_owned());
                }
                if public_key_hex.trim().is_empty()
                    || !public_key_hex.trim().bytes().all(|byte| byte.is_ascii_hexdigit())
                {
                    return Err("DNSTT public key must be a hexadecimal value.".to_owned());
                }
            }
            OuterTunnelKind::Slipstream {
                resolver,
                domain,
                keepalive_interval_seconds,
                congestion_control,
                ..
            } => {
                if resolver.trim().is_empty() || domain.trim().is_empty() {
                    return Err("Slipstream resolver and domain are required.".to_owned());
                }
                if *keepalive_interval_seconds == 0 {
                    return Err("Slipstream keepalive interval must be non-zero.".to_owned());
                }
                if !["bbr", "dcubic", "auto"].contains(&congestion_control.trim().to_ascii_lowercase().as_str()) {
                    return Err("Slipstream congestion control must be bbr, dcubic, or auto.".to_owned());
                }
            }
        }
        Ok(())
    }
}

pub struct OuterTunnelProcess {
    child: Option<Child>,
    local_listen_host: String,
    local_listen_port: u16,
}

impl OuterTunnelProcess {
    /// Starts a pinned DNSTT or Slipstream CLI without invoking a shell, then
    /// waits until its expected local TCP listener accepts connections.
    pub async fn start(config: OuterTunnelConfig) -> Result<Self, String> {
        config.validate()?;
        let mut command = Command::new(&config.binary_path);

        match &config.kind {
            OuterTunnelKind::Dnstt {
                resolver,
                public_key_hex,
                domain,
            } => {
                command
                    .arg("-udp")
                    .arg(resolver)
                    .arg("-pubkey")
                    .arg(public_key_hex)
                    .arg(domain)
                    .arg(format!("{}:{}", config.local_listen_host, config.local_listen_port));
            }
            OuterTunnelKind::Slipstream {
                resolver,
                domain,
                authoritative,
                keepalive_interval_seconds,
                congestion_control,
            } => {
                command
                    .arg("--tcp-listen-host")
                    .arg(&config.local_listen_host)
                    .arg("--tcp-listen-port")
                    .arg(config.local_listen_port.to_string())
                    .arg("--domain")
                    .arg(domain);
                command.arg(if *authoritative { "--authoritative" } else { "--resolver" }).arg(resolver);
                let congestion = congestion_control.trim().to_ascii_lowercase();
                if congestion != "auto" {
                    command.arg("--congestion-control").arg(congestion);
                }
                command
                    .arg("--keep-alive-interval")
                    .arg(keepalive_interval_seconds.to_string());
            }
        }

        command
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);

        let mut child = command
            .spawn()
            .map_err(|error| format!("Could not start DNS tunnel client: {error}"))?;

        let endpoint = (config.local_listen_host.as_str(), config.local_listen_port);
        let deadline = Instant::now() + STARTUP_TIMEOUT;

        loop {
            if let Some(status) = child
                .try_wait()
                .map_err(|error| format!("Could not inspect DNS tunnel client: {error}"))?
            {
                return Err(format!("DNS tunnel client exited during startup with status {status}."));
            }

            match TcpStream::connect(endpoint).await {
                Ok(stream) => {
                    drop(stream);
                    return Ok(Self {
                        child: Some(child),
                        local_listen_host: config.local_listen_host,
                        local_listen_port: config.local_listen_port,
                    });
                }
                Err(_) if Instant::now() < deadline => sleep(STARTUP_POLL).await,
                Err(error) => {
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    return Err(format!(
                        "DNS tunnel client did not open {}:{} within {} seconds: {error}",
                        config.local_listen_host,
                        config.local_listen_port,
                        STARTUP_TIMEOUT.as_secs()
                    ));
                }
            }
        }
    }

    pub fn local_tcp_endpoint(&self) -> (&str, u16) {
        (&self.local_listen_host, self.local_listen_port)
    }

    pub async fn stop(mut self) -> Result<(), String> {
        let Some(mut child) = self.child.take() else {
            return Ok(());
        };
        if child
            .try_wait()
            .map_err(|error| format!("Could not inspect DNS tunnel client on stop: {error}"))?
            .is_none()
        {
            child
                .kill()
                .await
                .map_err(|error| format!("Could not stop DNS tunnel client: {error}"))?;
        }
        child
            .wait()
            .await
            .map_err(|error| format!("Could not reap DNS tunnel client: {error}"))?;
        Ok(())
    }
}

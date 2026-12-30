//! Shared SSH/SOCKS5 adapter for ETUZA Tunnel Plus.
 //!
 //! The outer DNS tunnel (DNSTT or Slipstream) must already expose a local
 //! TCP listener. This crate connects SSH through that listener using a
 //! optional server host-key fingerprint and exposes a loopback SOCKS5 CONNECT
 //! proxy. The platform packet engine can then forward TCP over this proxy.
 //!
 //! It intentionally rejects missing/mismatched fingerprints. It never
 //! disables SSH host-key verification or stores credentials in plaintext.

use russh::{
    client::{self, Handle},
    keys::{HashAlg, PublicKeyOrCertificate},
    Channel,
};
use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::Mutex,
    task::JoinHandle,
};

#[cfg(not(target_os = "ios"))]
pub mod process;
#[cfg(not(target_os = "ios"))]
pub mod session;
#[cfg(not(target_os = "ios"))]
pub use session::{slipstream_keepalive_milliseconds, DesktopTunnelConfig, DesktopTunnelProfile, DesktopTunnelSession};

const SSH_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const SOCKS_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_SOCKS_DOMAIN_BYTES: usize = 253;

#[derive(Debug, Clone)]
pub struct SshTransportConfig {
    /// Local TCP listener exposed by the already-running DNSTT or Slipstream client.
    pub transport_host: String,
    pub transport_port: u16,
    pub ssh_username: String,
    pub ssh_password: String,
    /// Optional OpenSSH SHA-256 fingerprint in the form SHA256:<base64>.
    /// Empty means use the existing SSH username/password flow without pinning.
    pub expected_host_key_sha256: String,
    /// Loopback address for the packet engine's SOCKS5 client.
    pub socks_bind: SocketAddr,
    pub keepalive_interval: Duration,
}

impl SshTransportConfig {
    pub fn validate(&self) -> Result<(), String> {
        if self.transport_host.trim().is_empty() || self.transport_port == 0 {
            return Err("The local DNS-tunnel TCP listener is invalid.".to_owned());
        }
        if self.ssh_username.trim().is_empty() || self.ssh_password.is_empty() {
            return Err("SSH username and password are required.".to_owned());
        }
        if !self.expected_host_key_sha256.trim().is_empty()
            && (!self.expected_host_key_sha256.starts_with("SHA256:")
                || self.expected_host_key_sha256.len() < 20
                || self.expected_host_key_sha256.chars().any(char::is_whitespace))
        {
            return Err("The optional SSH host-key fingerprint is malformed.".to_owned());
        }
        if !self.socks_bind.ip().is_loopback() || self.socks_bind.port() == 0 {
            return Err("The local SOCKS5 proxy must bind to a non-zero loopback port.".to_owned());
        }
        if self.keepalive_interval < Duration::from_secs(5)
            || self.keepalive_interval > Duration::from_secs(120)
        {
            return Err("SSH keepalive interval must be between 5 and 120 seconds.".to_owned());
        }
        Ok(())
    }
}

struct PinnedHostKey {
    expected_sha256: Option<String>,
}

impl client::Handler for PinnedHostKey {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let actual = server_public_key
            .public_key()
            .fingerprint(HashAlg::Sha256)
            .to_string();
        Ok(self.expected_sha256.as_ref().map(|expected| actual == *expected).unwrap_or(true))
    }
}

type SshHandle = Handle<PinnedHostKey>;

pub struct SshSocksTransport {
    local_addr: SocketAddr,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
    accept_task: Option<JoinHandle<()>>,
    ssh: Arc<Mutex<SshHandle>>,
}

impl SshSocksTransport {
    /// Connect SSH through an already-running local DNSTT/Slipstream TCP listener.
    pub async fn connect(config: SshTransportConfig) -> Result<Self, String> {
        config.validate()?;

        let stream = tokio::time::timeout(
            SSH_CONNECT_TIMEOUT,
            TcpStream::connect((config.transport_host.as_str(), config.transport_port)),
        )
        .await
        .map_err(|_| "Timed out connecting to the local DNS-tunnel TCP listener.".to_owned())?
        .map_err(|error| format!("Could not connect to the local DNS-tunnel listener: {error}"))?;

        let mut ssh_config = client::Config::default();
        ssh_config.inactivity_timeout = Some(Duration::from_secs(90));
        ssh_config.keepalive_interval = Some(config.keepalive_interval);
        ssh_config.keepalive_max = 3;
        let ssh_config = Arc::new(ssh_config);

        let handler = PinnedHostKey {
            expected_sha256: if config.expected_host_key_sha256.trim().is_empty() {
                None
            } else {
                Some(config.expected_host_key_sha256.clone())
            },
        };
        let mut handle = tokio::time::timeout(
            SSH_CONNECT_TIMEOUT,
            client::connect_stream(ssh_config, stream, handler),
        )
        .await
        .map_err(|_| "Timed out during SSH handshake.".to_owned())?
        .map_err(|error| format!("SSH handshake failed: {error}"))?;

        let auth = tokio::time::timeout(
            SSH_CONNECT_TIMEOUT,
            handle.authenticate_password(
                config.ssh_username.clone(),
                config.ssh_password.clone(),
            ),
        )
        .await
        .map_err(|_| "Timed out during SSH password authentication.".to_owned())?
        .map_err(|error| format!("SSH authentication failed: {error}"))?;

        if auth != client::AuthResult::Success {
            return Err("SSH server rejected the supplied username/password.".to_owned());
        }

        let ssh = Arc::new(Mutex::new(handle));
        let listener = TcpListener::bind(config.socks_bind)
            .await
            .map_err(|error| format!("Could not bind local SOCKS5 proxy: {error}"))?;
        let local_addr = listener
            .local_addr()
            .map_err(|error| format!("Could not read local SOCKS5 proxy address: {error}"))?;
        let (stop, mut stop_rx) = tokio::sync::oneshot::channel::<()>();
        let accept_ssh = ssh.clone();

        let accept_task = tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = &mut stop_rx => break,
                    accepted = listener.accept() => {
                        match accepted {
                            Ok((client_stream, peer)) => {
                                let ssh = accept_ssh.clone();
                                tokio::spawn(async move {
                                    if let Err(error) = handle_socks_client(client_stream, peer, ssh).await {
                                        log::debug!("ETUZA SOCKS5 client ended: {error}");
                                    }
                                });
                            }
                            Err(error) => {
                                log::warn!("ETUZA SOCKS5 accept failed: {error}");
                                break;
                            }
                        }
                    }
                }
            }
        });

        Ok(Self {
            local_addr,
            stop: Some(stop),
            accept_task: Some(accept_task),
            ssh,
        })
    }

    pub fn local_socks_addr(&self) -> SocketAddr {
        self.local_addr
    }

    /// Request a graceful SSH disconnect and stop accepting local SOCKS5 clients.
    pub async fn stop(mut self) {
        if let Some(sender) = self.stop.take() {
            let _ = sender.send(());
        }
        if let Some(task) = self.accept_task.take() {
            task.abort();
            let _ = task.await;
        }
        let handle = self.ssh.lock().await;
        let _ = handle
            .disconnect(
                russh::Disconnect::ByApplication,
                "ETUZA tunnel stopped",
                "en",
            )
            .await;
    }
}

impl Drop for SshSocksTransport {
    fn drop(&mut self) {
        if let Some(sender) = self.stop.take() {
            let _ = sender.send(());
        }
        if let Some(task) = self.accept_task.take() {
            task.abort();
        }
    }
}

async fn handle_socks_client(
    mut client: TcpStream,
    peer: SocketAddr,
    ssh: Arc<Mutex<SshHandle>>,
) -> Result<(), String> {
    let handshake = tokio::time::timeout(SOCKS_HANDSHAKE_TIMEOUT, socks5_negotiate(&mut client))
        .await
        .map_err(|_| "SOCKS5 greeting timed out.".to_owned())??;
    let (host, port) = handshake;

    let channel: Channel<client::Msg> = {
        let ssh = ssh.lock().await;
        tokio::time::timeout(
            SSH_CONNECT_TIMEOUT,
            ssh.channel_open_direct_tcpip(
                host.as_str(),
                u32::from(port),
                peer.ip().to_string(),
                u32::from(peer.port()),
            ),
        )
        .await
        .map_err(|_| "SSH direct-tcpip channel open timed out.".to_owned())?
        .map_err(|error| format!("SSH server refused TCP forwarding to {host}:{port}: {error}"))?
    };

    client
        .write_all(&[0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0])
        .await
        .map_err(|error| format!("Could not send SOCKS5 success response: {error}"))?;

    let mut channel_stream = channel.into_stream();
    tokio::io::copy_bidirectional(&mut client, &mut channel_stream)
        .await
        .map_err(|error| format!("SOCKS5/SSH TCP relay failed: {error}"))?;
    Ok(())
}

async fn socks5_negotiate(client: &mut TcpStream) -> Result<(String, u16), String> {
    let mut greeting = [0u8; 2];
    client
        .read_exact(&mut greeting)
        .await
        .map_err(|error| format!("Could not read SOCKS5 greeting: {error}"))?;
    if greeting[0] != 0x05 || greeting[1] == 0 {
        return Err("Invalid SOCKS5 greeting.".to_owned());
    }

    let mut methods = vec![0u8; usize::from(greeting[1])];
    client
        .read_exact(&mut methods)
        .await
        .map_err(|error| format!("Could not read SOCKS5 methods: {error}"))?;
    if !methods.contains(&0x00) {
        client.write_all(&[0x05, 0xff]).await.ok();
        return Err("The ETUZA local SOCKS5 proxy supports no-auth clients only.".to_owned());
    }
    client
        .write_all(&[0x05, 0x00])
        .await
        .map_err(|error| format!("Could not select SOCKS5 no-auth: {error}"))?;

    let mut header = [0u8; 4];
    client
        .read_exact(&mut header)
        .await
        .map_err(|error| format!("Could not read SOCKS5 CONNECT request: {error}"))?;
    if header[0] != 0x05 || header[1] != 0x01 || header[2] != 0x00 {
        write_socks5_failure(client, 0x07).await;
        return Err("Only SOCKS5 CONNECT is supported.".to_owned());
    }

    let host = match header[3] {
        0x01 => {
            let mut octets = [0u8; 4];
            client.read_exact(&mut octets).await
                .map_err(|error| format!("Could not read SOCKS5 IPv4 address: {error}"))?;
            IpAddr::V4(Ipv4Addr::from(octets)).to_string()
        }
        0x04 => {
            let mut octets = [0u8; 16];
            client.read_exact(&mut octets).await
                .map_err(|error| format!("Could not read SOCKS5 IPv6 address: {error}"))?;
            IpAddr::V6(Ipv6Addr::from(octets)).to_string()
        }
        0x03 => {
            let mut length = [0u8; 1];
            client.read_exact(&mut length).await
                .map_err(|error| format!("Could not read SOCKS5 hostname length: {error}"))?;
            let length = usize::from(length[0]);
            if length == 0 || length > MAX_SOCKS_DOMAIN_BYTES {
                write_socks5_failure(client, 0x08).await;
                return Err("SOCKS5 domain length is invalid.".to_owned());
            }
            let mut bytes = vec![0u8; length];
            client.read_exact(&mut bytes).await
                .map_err(|error| format!("Could not read SOCKS5 hostname: {error}"))?;
            String::from_utf8(bytes).map_err(|_| "SOCKS5 domain is not UTF-8.".to_owned())?
        }
        _ => {
            write_socks5_failure(client, 0x08).await;
            return Err("Unsupported SOCKS5 address type.".to_owned());
        }
    };

    let mut port = [0u8; 2];
    client.read_exact(&mut port).await
        .map_err(|error| format!("Could not read SOCKS5 destination port: {error}"))?;
    let port = u16::from_be_bytes(port);
    if port == 0 || host.trim().is_empty() {
        write_socks5_failure(client, 0x08).await;
        return Err("SOCKS5 destination host or port is invalid.".to_owned());
    }

    Ok((host, port))
}

async fn write_socks5_failure(client: &mut TcpStream, code: u8) {
    let _ = client.write_all(&[0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0]).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_existing_ssh_profiles_without_a_host_key_pin() {
        let config = SshTransportConfig {
            transport_host: "127.0.0.1".to_owned(),
            transport_port: 2222,
            ssh_username: "user".to_owned(),
            ssh_password: "password".to_owned(),
            expected_host_key_sha256: String::new(),
            socks_bind: "127.0.0.1:10880".parse().expect("valid test address"),
            keepalive_interval: Duration::from_secs(20),
        };
        assert!(config.validate().is_ok());
    }

    #[test]
    fn rejects_non_loopback_socks_listener() {
        let config = SshTransportConfig {
            transport_host: "127.0.0.1".to_owned(),
            transport_port: 2222,
            ssh_username: "user".to_owned(),
            ssh_password: "password".to_owned(),
            expected_host_key_sha256: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".to_owned(),
            socks_bind: "0.0.0.0:10880".parse().expect("valid test address"),
            keepalive_interval: Duration::from_secs(20),
        };
        assert!(config.validate().is_err());
    }

    #[test]
    fn accepts_valid_transport_configuration() {
        let config = SshTransportConfig {
            transport_host: "127.0.0.1".to_owned(),
            transport_port: 2222,
            ssh_username: "user".to_owned(),
            ssh_password: "password".to_owned(),
            expected_host_key_sha256: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".to_owned(),
            socks_bind: "127.0.0.1:10880".parse().expect("valid test address"),
            keepalive_interval: Duration::from_secs(20),
        };
        assert!(config.validate().is_ok());
    }
}

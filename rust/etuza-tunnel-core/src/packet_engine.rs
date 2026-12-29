//! Shared userspace TCP-over-SOCKS5 packet engine.
//!
//! The engine owns no platform TUN handle. Platform adapters provide a
//! PacketDevice implementation and retain responsibility for routes, DNS,
//! interface addresses and their cleanup. TCP and IPv4/IPv6 DNS/53 are
//! forwarded; other UDP is not supported by this TCP-focused engine.

use crate::{device::PacketDevice, packet::udp_destination_port, socks5::socks5_connect, TunnelProtocol};
use futures::{SinkExt, StreamExt};
use serde::Serialize;
use netstack_smoltcp::StackBuilder;
use std::{
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, oneshot, Semaphore},
};

const DNS_CHANNEL_CAPACITY: usize = 50;
const DNS_WORKERS: usize = 20;
const TCP_CHANNEL_CAPACITY: usize = 256;
const DEVICE_POLL_INTERVAL: Duration = Duration::from_millis(1);

#[derive(Debug, Clone)]
pub struct PacketEngineConfig {
    pub protocol: TunnelProtocol,
    pub proxy_host: String,
    pub proxy_port: u16,
    pub mtu: u16,
    /// Slipstream mode uses larger TCP windows and relay copy buffers.
    pub slipstream_ssh: bool,
}

impl PacketEngineConfig {
    pub fn validate(&self) -> Result<(), String> {
        if self.proxy_host.trim().is_empty() {
            return Err("Local SOCKS5 host is empty".to_owned());
        }
        if self.proxy_port == 0 {
            return Err("Local SOCKS5 port must be between 1 and 65535".to_owned());
        }
        if !(576..=1500).contains(&self.mtu) {
            return Err("MTU must be between 576 and 1500".to_owned());
        }
        if self.slipstream_ssh != (self.protocol == TunnelProtocol::SlipstreamSsh) {
            return Err("Tunnel protocol and packet-engine mode do not match".to_owned());
        }
        Ok(())
    }
}

#[derive(Debug, Default)]
pub struct PacketEngineStats {
    uploaded_bytes: AtomicU64,
    downloaded_bytes: AtomicU64,
    tcp_connections: AtomicU64,
    tcp_failures: AtomicU64,
    dns_queries: AtomicU64,
    dns_failures: AtomicU64,
    unsupported_udp_packets: AtomicU64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct PacketEngineStatsSnapshot {
    pub uploaded_bytes: u64,
    pub downloaded_bytes: u64,
    pub tcp_connections: u64,
    pub tcp_failures: u64,
    pub dns_queries: u64,
    pub dns_failures: u64,
    pub unsupported_udp_packets: u64,
}

impl PacketEngineStats {
    pub fn snapshot(&self) -> PacketEngineStatsSnapshot {
        PacketEngineStatsSnapshot {
            uploaded_bytes: self.uploaded_bytes.load(Ordering::Relaxed),
            downloaded_bytes: self.downloaded_bytes.load(Ordering::Relaxed),
            tcp_connections: self.tcp_connections.load(Ordering::Relaxed),
            tcp_failures: self.tcp_failures.load(Ordering::Relaxed),
            dns_queries: self.dns_queries.load(Ordering::Relaxed),
            dns_failures: self.dns_failures.load(Ordering::Relaxed),
            unsupported_udp_packets: self.unsupported_udp_packets.load(Ordering::Relaxed),
        }
    }
}

#[derive(Clone)]
struct DnsPacket {
    source_ip: IpAddr,
    destination_ip: IpAddr,
    source_port: u16,
    payload: Vec<u8>,
}

/// Run the shared TCP packet engine until the supplied shutdown signal fires
/// or the device stops receiving packets. The caller controls its own runtime
/// and should run this future on a dedicated task.
pub async fn run_packet_engine<D>(
    device: Arc<D>,
    config: PacketEngineConfig,
    stats: Arc<PacketEngineStats>,
    mut shutdown: oneshot::Receiver<()>,
) -> Result<(), String>
where
    D: PacketDevice + 'static,
{
    config.validate()?;

    let tcp_window_size = if config.slipstream_ssh {
        2 * 1024 * 1024
    } else {
        0x3fff * 20
    };
    let relay_buffer_size = if config.slipstream_ssh {
        64 * 1024
    } else {
        16 * 1024
    };

    let (mut stack, tcp_runner, _udp_socket, tcp_listener) = StackBuilder::default()
        .enable_tcp(true)
        .enable_udp(false)
        .tcp_recv_buffer_size(tcp_window_size as u32)
        .tcp_send_buffer_size(tcp_window_size as u32)
        .mtu(usize::from(config.mtu))
        .build()
        .map_err(|error| format!("Could not create the shared TCP/IP stack: {error}"))?;

    let tcp_runner = tcp_runner.ok_or_else(|| "Shared TCP/IP stack has no runner".to_owned())?;
    let mut tcp_listener = tcp_listener.ok_or_else(|| "Shared TCP/IP stack has no TCP listener".to_owned())?;

    let (ingress_tx, mut ingress_rx) = mpsc::channel::<Vec<u8>>(TCP_CHANNEL_CAPACITY);
    let (egress_tx, mut egress_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let (dns_tx, mut dns_rx) = mpsc::channel::<DnsPacket>(DNS_CHANNEL_CAPACITY);

    let runner_task = tokio::spawn(async move {
        if let Err(error) = tcp_runner.await {
            log::warn!("Shared TCP/IP stack runner ended: {error}");
        }
    });

    let stack_output = egress_tx.clone();
    let stack_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                packet = ingress_rx.recv() => {
                    match packet {
                        Some(packet) => {
                            if let Err(error) = stack.send(packet).await {
                                log::warn!("Shared TCP/IP stack input failed: {error}");
                                break;
                            }
                        }
                        None => break,
                    }
                }
                packet = stack.next() => {
                    match packet {
                        Some(Ok(packet)) => {
                            let _ = stack_output.send(packet);
                        }
                        Some(Err(error)) => {
                            log::warn!("Shared TCP/IP stack output failed: {error}");
                            break;
                        }
                        None => break,
                    }
                }
            }
        }
    });

    let tcp_proxy_host = config.proxy_host.clone();
    let tcp_proxy_port = config.proxy_port;
    let tcp_stats = stats.clone();
    let tcp_task = tokio::spawn(async move {
        while let Some((stream, local_addr, remote_addr)) = tcp_listener.next().await {
            let proxy_host = tcp_proxy_host.clone();
            let stats = tcp_stats.clone();
            tokio::spawn(async move {
                relay_tcp_stream(stream, local_addr, remote_addr, proxy_host, tcp_proxy_port, relay_buffer_size, stats).await;
            });
        }
    });

    let dns_proxy_host = config.proxy_host.clone();
    let dns_proxy_port = config.proxy_port;
    let dns_stats = stats.clone();
    let dns_workers_task = tokio::spawn(async move {
        let semaphore = Arc::new(Semaphore::new(DNS_WORKERS));
        while let Some(dns) = dns_rx.recv().await {
            let permit = match semaphore.clone().acquire_owned().await {
                Ok(permit) => permit,
                Err(_) => break,
            };
            let proxy_host = dns_proxy_host.clone();
            let stats = dns_stats.clone();
            let output = egress_tx.clone();
            tokio::spawn(async move {
                let _permit = permit;
                stats.dns_queries.fetch_add(1, Ordering::Relaxed);
                match forward_dns_over_tcp(&proxy_host, dns_proxy_port, &dns, stats.clone()).await {
                    Ok(response) => {
                        let reply = build_dns_reply(&dns, &response);
                        let _ = output.send(reply);
                    }
                    Err(error) => {
                        stats.dns_failures.fetch_add(1, Ordering::Relaxed);
                        log::warn!("Shared DNS-over-TCP forwarding failed: {error}");
                    }
                }
            });
        }
    });

    let device_reader = device.clone();
    let reader_stats = stats.clone();
    let reader_task = tokio::spawn(async move {
        loop {
            match device_reader.try_receive_packet() {
                Ok(Some(packet)) => {
                    if let Some(dns) = parse_dns_packet(&packet) {
                        if dns_tx.try_send(dns).is_err() {
                            reader_stats.dns_failures.fetch_add(1, Ordering::Relaxed);
                            log::warn!("Shared DNS work queue is full; DNS query dropped");
                        }
                        continue;
                    }

                    // This data plane is TCP-only. DNS/UDP 53 was intercepted
                    // above; every other UDP packet is intentionally not relayed.
                    if is_udp_packet(&packet) {
                        reader_stats.unsupported_udp_packets.fetch_add(1, Ordering::Relaxed);
                        continue;
                    }

                    if ingress_tx.send(packet).await.is_err() {
                        break;
                    }
                }
                Ok(None) => tokio::time::sleep(DEVICE_POLL_INTERVAL).await,
                Err(error) => {
                    log::error!("Packet device receive failed: {error}");
                    break;
                }
            }
        }
    });

    let device_writer = device.clone();
    let writer_stats = stats.clone();
    let writer_task = tokio::spawn(async move {
        while let Some(packet) = egress_rx.recv().await {
            if let Err(error) = device_writer.send_packet(&packet) {
                writer_stats.tcp_failures.fetch_add(1, Ordering::Relaxed);
                log::warn!("Packet device send failed: {error}");
                break;
            }
        }
    });

    log::info!(
        "Shared ETUZA packet engine ready: protocol={}, MTU={}, TCP via SOCKS5, IPv4/IPv6 DNS via DNS-over-TCP; other UDP is unsupported",
        config.protocol.as_str(),
        config.mtu
    );

    let reader_result = tokio::select! {
        _ = &mut shutdown => Ok(()),
        result = reader_task => {
            match result {
                Ok(()) => Err("Packet device reader stopped".to_owned()),
                Err(error) => Err(format!("Packet device reader task failed: {error}")),
            }
        }
    };

    // Stop the packet pump before closing the underlying TUN session.
    stack_task.abort();
    tcp_task.abort();
    dns_workers_task.abort();
    writer_task.abort();
    runner_task.abort();

    if let Err(error) = device.shutdown() {
        log::warn!("Packet device shutdown reported an error: {error}");
    }

    reader_result
}

async fn relay_tcp_stream(
    tun_stream: netstack_smoltcp::TcpStream,
    local_addr: SocketAddr,
    remote_addr: SocketAddr,
    proxy_host: String,
    proxy_port: u16,
    copy_buffer_size: usize,
    stats: Arc<PacketEngineStats>,
) {
    let upstream = match socks5_connect(&proxy_host, proxy_port, remote_addr, true).await {
        Ok(stream) => stream,
        Err(error) => {
            stats.tcp_failures.fetch_add(1, Ordering::Relaxed);
            log::warn!("SOCKS5 CONNECT {local_addr} -> {remote_addr} failed: {error}");
            return;
        }
    };

    stats.tcp_connections.fetch_add(1, Ordering::Relaxed);
    let (mut tun_reader, mut tun_writer) = tokio::io::split(tun_stream);
    let (mut upstream_reader, mut upstream_writer) = tokio::io::split(upstream);

    match tokio::try_join!(
        copy_and_count(&mut tun_reader, &mut upstream_writer, &stats.uploaded_bytes, copy_buffer_size),
        copy_and_count(&mut upstream_reader, &mut tun_writer, &stats.downloaded_bytes, copy_buffer_size),
    ) {
        Ok((uploaded, downloaded)) => {
            log::debug!("Shared TCP flow {remote_addr} closed: upload={uploaded}, download={downloaded}");
        }
        Err(error) => {
            stats.tcp_failures.fetch_add(1, Ordering::Relaxed);
            log::debug!("Shared TCP flow {remote_addr} ended: {error}");
        }
    }
}

async fn copy_and_count<R, W>(
    reader: &mut R,
    writer: &mut W,
    counter: &AtomicU64,
    buffer_size: usize,
) -> io::Result<u64>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut buffer = vec![0u8; buffer_size.max(1024)];
    let mut total = 0u64;
    loop {
        let read = reader.read(&mut buffer).await?;
        if read == 0 {
            writer.shutdown().await?;
            return Ok(total);
        }
        writer.write_all(&buffer[..read]).await?;
        let amount = read as u64;
        counter.fetch_add(amount, Ordering::Relaxed);
        total += amount;
    }
}

async fn forward_dns_over_tcp(
    proxy_host: &str,
    proxy_port: u16,
    dns: &DnsPacket,
    stats: Arc<PacketEngineStats>,
) -> io::Result<Vec<u8>> {
    if dns.payload.is_empty() || dns.payload.len() > u16::MAX as usize {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "DNS query length is invalid"));
    }

    let target = SocketAddr::new(dns.destination_ip, 53);
    let mut stream = socks5_connect(proxy_host, proxy_port, target, true).await?;
    let length = dns.payload.len() as u16;

    stream.write_all(&length.to_be_bytes()).await?;
    stream.write_all(&dns.payload).await?;
    stream.flush().await?;

    let mut response_length = [0u8; 2];
    stream.read_exact(&mut response_length).await?;
    let response_length = u16::from_be_bytes(response_length) as usize;
    if !(12..=u16::MAX as usize).contains(&response_length) {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "DNS response length is invalid"));
    }

    let mut response = vec![0u8; response_length];
    stream.read_exact(&mut response).await?;
    stats.uploaded_bytes.fetch_add(dns.payload.len() as u64, Ordering::Relaxed);
    stats.downloaded_bytes.fetch_add(response.len() as u64, Ordering::Relaxed);
    Ok(response)
}

fn parse_dns_packet(packet: &[u8]) -> Option<DnsPacket> {
    match packet.first().copied()? >> 4 {
        4 => parse_ipv4_dns_packet(packet),
        6 => parse_ipv6_dns_packet(packet),
        _ => None,
    }
}

fn parse_ipv4_dns_packet(packet: &[u8]) -> Option<DnsPacket> {
    if packet.len() < 28 || packet[0] >> 4 != 4 || packet[9] != 17 {
        return None;
    }
    let header_length = ((packet[0] & 0x0f) as usize).checked_mul(4)?;
    if header_length < 20 || header_length.checked_add(8)? > packet.len() {
        return None;
    }
    let total_length = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    if total_length > packet.len() || total_length < header_length + 8 {
        return None;
    }
    let fragment = u16::from_be_bytes([packet[6], packet[7]]);
    if fragment & 0x3fff != 0 {
        return None;
    }
    let udp_length = u16::from_be_bytes([packet[header_length + 4], packet[header_length + 5]]) as usize;
    if udp_length < 8 || header_length.checked_add(udp_length)? > total_length {
        return None;
    }
    let source_port = u16::from_be_bytes([packet[header_length], packet[header_length + 1]]);
    let destination_port = u16::from_be_bytes([packet[header_length + 2], packet[header_length + 3]]);
    if destination_port != 53 {
        return None;
    }
    let payload_start = header_length + 8;
    let payload_end = header_length + udp_length;
    if payload_end <= payload_start {
        return None;
    }
    Some(DnsPacket {
        source_ip: IpAddr::V4(Ipv4Addr::new(packet[12], packet[13], packet[14], packet[15])),
        destination_ip: IpAddr::V4(Ipv4Addr::new(packet[16], packet[17], packet[18], packet[19])),
        source_port,
        payload: packet[payload_start..payload_end].to_vec(),
    })
}

/// Parse IPv6 UDP DNS packets, including the common Hop-by-Hop, Routing,
/// Destination Options, Fragment and AH extension headers. Fragmented DNS
/// datagrams are rejected rather than forwarding incomplete queries.
fn parse_ipv6_dns_packet(packet: &[u8]) -> Option<DnsPacket> {
    if packet.len() < 48 || packet[0] >> 4 != 6 {
        return None;
    }
    let payload_length = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    let total_length = 40usize.checked_add(payload_length)?;
    if total_length > packet.len() || payload_length < 8 {
        return None;
    }

    let source_ip = IpAddr::V6(std::net::Ipv6Addr::from(<[u8; 16]>::try_from(&packet[8..24]).ok()?));
    let destination_ip = IpAddr::V6(std::net::Ipv6Addr::from(<[u8; 16]>::try_from(&packet[24..40]).ok()?));

    let mut next_header = packet[6];
    let mut offset = 40usize;
    // A bounded walk prevents malformed extension chains from consuming CPU.
    for _ in 0..8 {
        match next_header {
            17 => break,
            // Hop-by-Hop, Routing, Destination Options.
            0 | 43 | 60 => {
                if offset + 2 > total_length {
                    return None;
                }
                let following = packet[offset];
                let length = (usize::from(packet[offset + 1]) + 1).checked_mul(8)?;
                if length < 8 || offset.checked_add(length)? > total_length {
                    return None;
                }
                next_header = following;
                offset += length;
            }
            // Fragment header. Only atomic fragments are accepted.
            44 => {
                if offset + 8 > total_length {
                    return None;
                }
                let fragment_field = u16::from_be_bytes([packet[offset + 2], packet[offset + 3]]);
                if fragment_field & 0xfff9 != 0 {
                    return None;
                }
                next_header = packet[offset];
                offset += 8;
            }
            // Authentication Header.
            51 => {
                if offset + 2 > total_length {
                    return None;
                }
                let following = packet[offset];
                let length = (usize::from(packet[offset + 1]) + 2).checked_mul(4)?;
                if length < 8 || offset.checked_add(length)? > total_length {
                    return None;
                }
                next_header = following;
                offset += length;
            }
            _ => return None,
        }
    }
    if next_header != 17 || offset + 8 > total_length {
        return None;
    }

    let source_port = u16::from_be_bytes([packet[offset], packet[offset + 1]]);
    let destination_port = u16::from_be_bytes([packet[offset + 2], packet[offset + 3]]);
    let udp_length = u16::from_be_bytes([packet[offset + 4], packet[offset + 5]]) as usize;
    if destination_port != 53 || udp_length < 8 || offset.checked_add(udp_length)? > total_length {
        return None;
    }
    let payload_start = offset + 8;
    let payload_end = offset + udp_length;
    if payload_end <= payload_start {
        return None;
    }

    Some(DnsPacket {
        source_ip,
        destination_ip,
        source_port,
        payload: packet[payload_start..payload_end].to_vec(),
    })
}

fn is_udp_packet(packet: &[u8]) -> bool {
    match packet.first().copied().unwrap_or_default() >> 4 {
        4 => packet.len() >= 20 && packet.get(9) == Some(&17),
        6 => udp_destination_port(packet).is_some() || (packet.len() >= 40 && packet.get(6) == Some(&17)),
        _ => false,
    }
}

fn build_dns_reply(query: &DnsPacket, payload: &[u8]) -> Vec<u8> {
    match (query.source_ip, query.destination_ip) {
        (IpAddr::V4(source), IpAddr::V4(destination)) => {
            build_ipv4_dns_reply(source, destination, query.source_port, payload)
        }
        (IpAddr::V6(source), IpAddr::V6(destination)) => {
            build_ipv6_dns_reply(source, destination, query.source_port, payload)
        }
        _ => Vec::new(),
    }
}

fn build_ipv4_dns_reply(source: Ipv4Addr, destination: Ipv4Addr, source_port: u16, payload: &[u8]) -> Vec<u8> {
    let udp_length = 8 + payload.len();
    let total_length = 20 + udp_length;
    if total_length > u16::MAX as usize {
        return Vec::new();
    }
    let mut packet = vec![0u8; total_length];
    packet[0] = 0x45;
    packet[2..4].copy_from_slice(&(total_length as u16).to_be_bytes());
    packet[6..8].copy_from_slice(&0x4000u16.to_be_bytes());
    packet[8] = 64;
    packet[9] = 17;
    packet[12..16].copy_from_slice(&destination.octets());
    packet[16..20].copy_from_slice(&source.octets());
    let checksum = ipv4_checksum(&packet[..20]);
    packet[10..12].copy_from_slice(&checksum.to_be_bytes());
    packet[20..22].copy_from_slice(&53u16.to_be_bytes());
    packet[22..24].copy_from_slice(&source_port.to_be_bytes());
    packet[24..26].copy_from_slice(&(udp_length as u16).to_be_bytes());
    packet[28..].copy_from_slice(payload);
    packet
}

fn build_ipv6_dns_reply(source: std::net::Ipv6Addr, destination: std::net::Ipv6Addr, source_port: u16, payload: &[u8]) -> Vec<u8> {
    let udp_length = 8 + payload.len();
    if udp_length > u16::MAX as usize {
        return Vec::new();
    }
    let mut packet = vec![0u8; 40 + udp_length];
    packet[0] = 0x60;
    packet[4..6].copy_from_slice(&(udp_length as u16).to_be_bytes());
    packet[6] = 17;
    packet[7] = 64;
    packet[8..24].copy_from_slice(&destination.octets());
    packet[24..40].copy_from_slice(&source.octets());
    packet[40..42].copy_from_slice(&53u16.to_be_bytes());
    packet[42..44].copy_from_slice(&source_port.to_be_bytes());
    packet[44..46].copy_from_slice(&(udp_length as u16).to_be_bytes());
    packet[48..].copy_from_slice(payload);

    let checksum = ipv6_udp_checksum(
        &destination.octets(),
        &source.octets(),
        &packet[40..],
    );
    packet[46..48].copy_from_slice(&checksum.to_be_bytes());
    packet
}

fn ipv6_udp_checksum(source: &[u8; 16], destination: &[u8; 16], udp_packet: &[u8]) -> u16 {
    let mut sum = 0u64;
    for chunk in source.chunks_exact(2).chain(destination.chunks_exact(2)).chain(udp_packet.chunks(2)) {
        let word = if chunk.len() == 2 {
            u16::from_be_bytes([chunk[0], chunk[1]]) as u64
        } else {
            (u16::from(chunk[0]) << 8) as u64
        };
        sum += word;
    }
    let length = (udp_packet.len() as u32).to_be_bytes();
    sum += u16::from_be_bytes([length[0], length[1]]) as u64;
    sum += u16::from_be_bytes([length[2], length[3]]) as u64;
    sum += 17; // Next Header = UDP.
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    let checksum = !(sum as u16);
    if checksum == 0 { 0xffff } else { checksum }
}

fn ipv4_checksum(header: &[u8]) -> u16 {
    let mut sum = 0u32;
    for chunk in header.chunks(2) {
        let word = if chunk.len() == 2 {
            u16::from_be_bytes([chunk[0], chunk[1]]) as u32
        } else {
            (chunk[0] as u32) << 8
        };
        sum += word;
    }
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ipv4_dns_packet() -> Vec<u8> {
        let payload = vec![0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        let mut packet = vec![0u8; 20 + 8 + payload.len()];
        packet[0] = 0x45;
        let total_length = packet.len() as u16;
        packet[2..4].copy_from_slice(&total_length.to_be_bytes());
        packet[8] = 64;
        packet[9] = 17;
        packet[12..16].copy_from_slice(&[10, 0, 0, 2]);
        packet[16..20].copy_from_slice(&[8, 8, 8, 8]);
        packet[20..22].copy_from_slice(&53000u16.to_be_bytes());
        packet[22..24].copy_from_slice(&53u16.to_be_bytes());
        packet[24..26].copy_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
        packet[28..].copy_from_slice(&payload);
        packet
    }

    fn ipv6_dns_packet() -> Vec<u8> {
        let payload = vec![0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        let mut packet = vec![0u8; 40 + 8 + payload.len()];
        packet[0] = 0x60;
        packet[4..6].copy_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
        packet[6] = 17;
        packet[7] = 64;
        packet[8..24].copy_from_slice(&"2001:db8::2".parse::<std::net::Ipv6Addr>().unwrap().octets());
        packet[24..40].copy_from_slice(&"2001:4860:4860::8888".parse::<std::net::Ipv6Addr>().unwrap().octets());
        packet[40..42].copy_from_slice(&53000u16.to_be_bytes());
        packet[42..44].copy_from_slice(&53u16.to_be_bytes());
        packet[44..46].copy_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
        packet[48..].copy_from_slice(&payload);
        packet
    }

    #[test]
    fn intercepts_ipv6_dns_and_builds_a_valid_udp_response() {
        let query = parse_dns_packet(&ipv6_dns_packet()).expect("IPv6 DNS packet");
        assert_eq!(query.source_ip, "2001:db8::2".parse::<IpAddr>().unwrap());
        assert_eq!(query.destination_ip, "2001:4860:4860::8888".parse::<IpAddr>().unwrap());

        let response = vec![0x12, 0x34, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0];
        let packet = build_dns_reply(&query, &response);
        assert_eq!(packet[0] >> 4, 6);
        assert_eq!(&packet[8..24], &"2001:4860:4860::8888".parse::<std::net::Ipv6Addr>().unwrap().octets());
        assert_eq!(&packet[24..40], &"2001:db8::2".parse::<std::net::Ipv6Addr>().unwrap().octets());
        assert_eq!(u16::from_be_bytes([packet[40], packet[41]]), 53);
        assert_eq!(u16::from_be_bytes([packet[42], packet[43]]), 53000);
        assert_ne!(u16::from_be_bytes([packet[46], packet[47]]), 0);
    }

    #[test]
    fn rejects_non_dns_ipv6_udp_packets() {
        let mut packet = ipv6_dns_packet();
        packet[42..44].copy_from_slice(&443u16.to_be_bytes());
        assert!(parse_dns_packet(&packet).is_none());
    }

    #[test]
    fn intercepts_only_valid_ipv4_dns_queries() {
        let packet = ipv4_dns_packet();
        let dns = parse_ipv4_dns_packet(&packet).unwrap();
        assert_eq!(dns.source_port, 53000);
        assert_eq!(dns.destination_ip, Ipv4Addr::new(8, 8, 8, 8));

        let mut bad = packet.clone();
        bad[22..24].copy_from_slice(&443u16.to_be_bytes());
        assert!(parse_ipv4_dns_packet(&bad).is_none());
    }

    #[test]
    fn rejects_fragmented_dns_packets() {
        let mut packet = ipv4_dns_packet();
        packet[6..8].copy_from_slice(&0x2000u16.to_be_bytes());
        assert!(parse_ipv4_dns_packet(&packet).is_none());
    }

    #[test]
    fn creates_ipv4_udp_dns_reply_with_valid_header_checksum() {
        let query = parse_ipv4_dns_packet(&ipv4_dns_packet()).unwrap();
        let response = vec![0x12, 0x34, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0];
        let packet = build_dns_reply(&query, &response);
        assert_eq!(&packet[12..16], &[8, 8, 8, 8]);
        assert_eq!(&packet[16..20], &[10, 0, 0, 2]);
        assert_eq!(ipv4_checksum(&packet[..20]), 0);
    }

    #[test]
    fn config_rejects_mismatched_protocol_mode() {
        let config = PacketEngineConfig {
            protocol: TunnelProtocol::DnsttSsh,
            proxy_host: "127.0.0.1".to_owned(),
            proxy_port: 1080,
            mtu: 1400,
            slipstream_ssh: true,
        };
        assert!(config.validate().is_err());
    }
}

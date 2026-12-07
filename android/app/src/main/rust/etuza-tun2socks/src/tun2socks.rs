use futures::{SinkExt, StreamExt};
use log::{error, info, warn};
use netstack_smoltcp::{AnyIpPktFrame, StackBuilder};
use parking_lot::Mutex;
use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::fd::{IntoRawFd, OwnedFd, RawFd};
use std::os::raw::c_void;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc as std_mpsc;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot, Semaphore, Mutex as AsyncMutex};

static RUNNING: AtomicBool = AtomicBool::new(false);
static SHUTDOWN: Mutex<Option<oneshot::Sender<()>>> = Mutex::new(None);
static UPLOAD_BYTES: AtomicU64 = AtomicU64::new(0);
static DOWNLOAD_BYTES: AtomicU64 = AtomicU64::new(0);

const DNS_WORKERS: usize = 20;
const DNS_WORK_CHANNEL_CAPACITY: usize = 50;
const DNS_POOL_MAX_PER_RESOLVER: usize = 20;
const DNS_CONNECT_TIMEOUT: Duration = Duration::from_secs(7);
const DNS_QUERY_TIMEOUT: Duration = Duration::from_secs(8);

static DNS_POOL_OPENED: AtomicU64 = AtomicU64::new(0);
static DNS_POOL_REUSED: AtomicU64 = AtomicU64::new(0);
static DNS_POOL_RETRIES: AtomicU64 = AtomicU64::new(0);

#[derive(Clone)]
struct ProxyConfig {
    host: String,
    port: u16,
}

#[derive(Clone)]
struct DnsPacket {
    source_ip: Ipv4Addr,
    destination_ip: Ipv4Addr,
    source_port: u16,
    payload: Vec<u8>,
}

/// Keeps reusable DNS-over-TCP streams through the local SOCKS5/SSH bridge.
/// One DNS query uses a stream exclusively; after the length-prefixed response
/// is read, the stream returns to the pool for the next query.
struct DnsConnectionPool {
    proxy: ProxyConfig,
    connections: AsyncMutex<HashMap<Ipv4Addr, Vec<TcpStream>>>,
}

impl DnsConnectionPool {
    fn new(proxy: ProxyConfig) -> Self {
        Self {
            proxy,
            connections: AsyncMutex::new(HashMap::new()),
        }
    }

    async fn forward(&self, dns: &DnsPacket) -> io::Result<Vec<u8>> {
        let destination = dns.destination_ip;
        let mut cached = {
            let mut pools = self.connections.lock().await;
            pools.get_mut(&destination).and_then(|streams| streams.pop())
        };

        if cached.is_some() {
            let reused = DNS_POOL_REUSED.fetch_add(1, Ordering::Relaxed) + 1;
            if reused == 1 || reused % 100 == 0 {
                info!(
                    "DNS connection pool reuse count={reused}, opened={}, retries={}",
                    DNS_POOL_OPENED.load(Ordering::Relaxed),
                    DNS_POOL_RETRIES.load(Ordering::Relaxed)
                );
            }
        }

        let target = SocketAddr::new(IpAddr::V4(destination), 53);
        let mut last_error = None;

        // A pooled TCP connection may have been closed by the resolver while
        // idle. Retry once with a fresh SOCKS5/SSH channel before dropping DNS.
        for attempt in 0..2 {
            let mut stream = match cached.take() {
                Some(stream) => stream,
                None => {
                    let connected = tokio::time::timeout(
                        DNS_CONNECT_TIMEOUT,
                        socks5_connect(&self.proxy, target),
                    )
                    .await;
                    match connected {
                        Ok(Ok(stream)) => {
                            DNS_POOL_OPENED.fetch_add(1, Ordering::Relaxed);
                            stream
                        }
                        Ok(Err(error)) => {
                            last_error = Some(error);
                            if attempt == 0 {
                                DNS_POOL_RETRIES.fetch_add(1, Ordering::Relaxed);
                                continue;
                            }
                            break;
                        }
                        Err(_) => {
                            last_error = Some(io::Error::new(
                                io::ErrorKind::TimedOut,
                                "DNS SOCKS5/SSH connect timed out",
                            ));
                            if attempt == 0 {
                                DNS_POOL_RETRIES.fetch_add(1, Ordering::Relaxed);
                                continue;
                            }
                            break;
                        }
                    }
                }
            };

            match tokio::time::timeout(
                DNS_QUERY_TIMEOUT,
                exchange_dns_over_tcp(&mut stream, &dns.payload),
            )
            .await
            {
                Ok(Ok(response)) => {
                    UPLOAD_BYTES.fetch_add(dns.payload.len() as u64, Ordering::Relaxed);
                    DOWNLOAD_BYTES.fetch_add(response.len() as u64, Ordering::Relaxed);
                    let mut pools = self.connections.lock().await;
                    let streams = pools.entry(destination).or_default();
                    if streams.len() < DNS_POOL_MAX_PER_RESOLVER {
                        streams.push(stream);
                    }
                    return Ok(response);
                }
                Ok(Err(error)) => last_error = Some(error),
                Err(_) => {
                    last_error = Some(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "DNS-over-TCP response timed out",
                    ));
                }
            }

            // Do not return an errored stream to the pool: the response frame
            // may have been partially consumed and the next DNS frame misaligned.
            if attempt == 0 {
                DNS_POOL_RETRIES.fetch_add(1, Ordering::Relaxed);
            }
        }

        Err(last_error.unwrap_or_else(|| {
            io::Error::new(io::ErrorKind::Other, "DNS-over-TCP failed after retry")
        }))
    }
}

async fn exchange_dns_over_tcp(
    stream: &mut TcpStream,
    payload: &[u8],
) -> io::Result<Vec<u8>> {
    let length = u16::try_from(payload.len())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "DNS packet too large"))?;
    stream.write_all(&length.to_be_bytes()).await?;
    stream.write_all(payload).await?;
    stream.flush().await?;

    let mut size = [0u8; 2];
    stream.read_exact(&mut size).await?;
    let response_length = u16::from_be_bytes(size) as usize;
    if response_length == 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "Empty DNS response"));
    }
    let mut response = vec![0u8; response_length];
    stream.read_exact(&mut response).await?;
    Ok(response)
}

pub fn stats() -> (u64, u64) {
    (
        UPLOAD_BYTES.load(Ordering::Relaxed),
        DOWNLOAD_BYTES.load(Ordering::Relaxed),
    )
}

pub fn start(
    runtime: &'static tokio::runtime::Runtime,
    fd: OwnedFd,
    mtu: usize,
    proxy_host: String,
    proxy_port: u16,
) -> Result<(), String> {
    // The duplicated TUN descriptor is transferred to Rust and always closed here.
    if RUNNING.swap(true, Ordering::SeqCst) {
        return Err("Rust TUN engine is already running".into());
    }

    UPLOAD_BYTES.store(0, Ordering::Relaxed);
    DOWNLOAD_BYTES.store(0, Ordering::Relaxed);

    if proxy_host.trim().is_empty() || proxy_port == 0 || !(576..=1500).contains(&mtu) {
        RUNNING.store(false, Ordering::SeqCst);
        return Err("Invalid TUN or SOCKS5 settings".into());
    }

    let raw_fd = fd.into_raw_fd();
    unsafe {
        let flags = libc::fcntl(raw_fd, libc::F_GETFL);
        if flags >= 0 {
            let _ = libc::fcntl(raw_fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
    }

    let proxy = ProxyConfig { host: proxy_host, port: proxy_port };
    let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
    let (started_tx, started_rx) = std_mpsc::sync_channel::<Result<(), String>>(1);
    let task_started_tx = started_tx.clone();
    *SHUTDOWN.lock() = Some(shutdown_tx);

    runtime.spawn(async move {
        let result = run_tun2socks(raw_fd, mtu, proxy, shutdown_rx, started_tx).await;
        if let Err(error) = result {
            let _ = task_started_tx.send(Err(error.to_string()));
            error!("Rust TUN engine stopped with error: {error}");
        } else {
            info!("Rust TUN engine stopped");
        }

        RUNNING.store(false, Ordering::SeqCst);
        *SHUTDOWN.lock() = None;
        unsafe { libc::close(raw_fd); }
    });

    match started_rx.recv_timeout(Duration::from_secs(8)) {
        Ok(Ok(())) => Ok(()),
        Ok(Err(message)) => {
            stop();
            Err(message)
        }
        Err(std_mpsc::RecvTimeoutError::Timeout) => {
            stop();
            Err("Rust TUN engine startup timed out".into())
        }
        Err(std_mpsc::RecvTimeoutError::Disconnected) => {
            stop();
            Err("Rust TUN engine exited during startup".into())
        }
    }
}

pub fn stop() {
    RUNNING.store(false, Ordering::SeqCst);
    if let Some(sender) = SHUTDOWN.lock().take() {
        let _ = sender.send(());
    }
}

async fn run_tun2socks(
    fd: RawFd,
    mtu: usize,
    proxy: ProxyConfig,
    shutdown_rx: oneshot::Receiver<()>,
    started_tx: std_mpsc::SyncSender<Result<(), String>>,
) -> io::Result<()> {
    info!("Building Rust TUN stack (MTU from Android VpnService)");
    let (mut stack, tcp_runner, _udp_socket, tcp_listener) = StackBuilder::default()
        .enable_tcp(true)
        .enable_udp(false)
        .mtu(mtu)
        .build()?;

    let tcp_runner = tcp_runner.ok_or_else(|| io::Error::other("TUN stack has no TCP runner"))?;
    let mut tcp_listener = tcp_listener.ok_or_else(|| io::Error::other("TUN stack has no TCP listener"))?;

    let (ingress_tx, mut ingress_rx) = mpsc::channel::<AnyIpPktFrame>(256);
    let (egress_tx, mut egress_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let (dns_tx, mut dns_rx) = mpsc::channel::<DnsPacket>(DNS_WORK_CHANNEL_CAPACITY);

    // Keep at most 20 DNS exchanges active, queue up to 50 packets, and reuse
    // established DNS-over-TCP channels instead of creating one SSH channel per query.
    let dns_pool = Arc::new(DnsConnectionPool::new(proxy.clone()));
    let dns_egress = egress_tx.clone();
    info!(
        "DNS BOOSTER active: {DNS_WORKERS} workers, queue={DNS_WORK_CHANNEL_CAPACITY}, persistent DNS/TCP pool up to {DNS_POOL_MAX_PER_RESOLVER} channels per resolver"
    );
    let dns_workers_task = tokio::spawn(async move {
        let semaphore = Arc::new(Semaphore::new(DNS_WORKERS));
        while let Some(dns) = dns_rx.recv().await {
            let permit = match semaphore.clone().acquire_owned().await {
                Ok(permit) => permit,
                Err(_) => break,
            };
            let pool = Arc::clone(&dns_pool);
            let output = dns_egress.clone();
            tokio::spawn(async move {
                let _permit = permit;
                match pool.forward(&dns).await {
                    Ok(response) => {
                        let reply = build_dns_reply(&dns, &response);
                        let _ = output.send(reply);
                    }
                    Err(error) => warn!("DNS over SSH/SOCKS5 failed: {error}"),
                }
            });
        }
    });

    let runner_task = tokio::spawn(async move {
        if let Err(error) = tcp_runner.await {
            warn!("TCP stack runner ended: {error}");
        }
    });

    let stack_egress = egress_tx.clone();
    let stack_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                packet = ingress_rx.recv() => {
                    match packet {
                        Some(packet) => {
                            if let Err(error) = stack.send(packet).await {
                                warn!("TUN stack input failed: {error}");
                                break;
                            }
                        }
                        None => break,
                    }
                }
                packet = stack.next() => {
                    match packet {
                        Some(Ok(packet)) => {
                            let _ = stack_egress.send(packet);
                        }
                        Some(Err(error)) => {
                            warn!("TUN stack output failed: {error}");
                            break;
                        }
                        None => break,
                    }
                }
            }
        }
    });

    let tcp_proxy = proxy.clone();
    let tcp_task = tokio::spawn(async move {
        while let Some((stream, local_addr, remote_addr)) = tcp_listener.next().await {
            let proxy = tcp_proxy.clone();
            tokio::spawn(async move {
                relay_tcp_stream(stream, local_addr, remote_addr, proxy).await;
            });
        }
    });

    let writer_task = tokio::spawn(async move {
        while let Some(packet) = egress_rx.recv().await {
            loop {
                let written = unsafe {
                    libc::write(fd, packet.as_ptr() as *const c_void, packet.len())
                };
                if written == packet.len() as isize {
                    break;
                }
                if written < 0 {
                    let error = io::Error::last_os_error();
                    if error.kind() == io::ErrorKind::WouldBlock
                        || error.raw_os_error() == Some(libc::EINTR)
                    {
                        tokio::time::sleep(Duration::from_millis(1)).await;
                        continue;
                    }
                    warn!("TUN packet write failed: {error}");
                } else {
                    warn!("TUN packet write was partial");
                }
                break;
            }
        }
    });

    let udp_fallback_egress = egress_tx.clone();
    let reader_task = tokio::spawn(async move {
        let mut buffer = vec![0u8; 65535];
        while RUNNING.load(Ordering::SeqCst) {
            let read = unsafe {
                libc::read(fd, buffer.as_mut_ptr() as *mut c_void, buffer.len())
            };
            if read > 0 {
                let packet = &buffer[..read as usize];

                if let Some(dns) = parse_dns_packet(packet) {
                    if dns_tx.try_send(dns).is_err() {
                        warn!("DNS work channel full or closed; query dropped");
                    }
                    continue;
                }

                // The SSH SOCKS5 bridge carries TCP. For UDP/443 (QUIC/HTTP3),
                // return ICMP Port Unreachable so compatible apps can switch to
                // HTTPS over TCP immediately instead of waiting for QUIC timeouts.
                // Other non-DNS UDP remains unsupported and is dropped.
                if is_ipv4_udp(packet) {
                    if udp_destination_port_ipv4(packet) == Some(443) {
                        if let Some(reply) = build_udp_port_unreachable(packet) {
                            let _ = udp_fallback_egress.send(reply);
                        }
                    }
                    continue;
                }

                if ingress_tx.send(packet.to_vec()).await.is_err() {
                    break;
                }
            } else {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::WouldBlock
                    || error.raw_os_error() == Some(libc::EINTR)
                {
                    tokio::time::sleep(Duration::from_millis(1)).await;
                    continue;
                }
                break;
            }
        }
    });

    let _ = started_tx.send(Ok(()));
    info!("Rust TUN stack ready: TCP via local SOCKS5; DNS UDP converted to DNS-over-TCP");

    tokio::select! {
        _ = reader_task => info!("TUN descriptor reader finished"),
        _ = shutdown_rx => info!("Rust TUN shutdown requested"),
    }

    RUNNING.store(false, Ordering::SeqCst);
    runner_task.abort();
    dns_workers_task.abort();
    stack_task.abort();
    tcp_task.abort();
    writer_task.abort();
    Ok(())
}

async fn copy_and_count<R, W>(
    reader: &mut R,
    writer: &mut W,
    counter: &'static AtomicU64,
) -> io::Result<u64>
where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let mut buffer = vec![0u8; 16 * 1024];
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

async fn relay_tcp_stream(
    mut tun_stream: netstack_smoltcp::TcpStream,
    local_addr: SocketAddr,
    remote_addr: SocketAddr,
    proxy: ProxyConfig,
) {
    match socks5_connect(&proxy, remote_addr).await {
        Ok(mut upstream) => {
            info!("SOCKS5 CONNECT {local_addr} -> {remote_addr}");
            // Count each direction while bytes are actually flowing. The
            // previous copy_bidirectional counters were only returned when
            // both halves closed, which made long-lived HTTPS streams appear
            // to have zero traffic for most of their lifetime.
            let (mut tun_reader, mut tun_writer) = tokio::io::split(tun_stream);
            let (mut upstream_reader, mut upstream_writer) = tokio::io::split(upstream);
            match tokio::try_join!(
                copy_and_count(&mut tun_reader, &mut upstream_writer, &UPLOAD_BYTES),
                copy_and_count(&mut upstream_reader, &mut tun_writer, &DOWNLOAD_BYTES),
            ) {
                Ok((uploaded, downloaded)) => {
                    info!("TCP traffic {remote_addr}: uploaded={uploaded} downloaded={downloaded}");
                }
                Err(error) => warn!("TCP relay ended for {remote_addr}: {error}"),
            }
        }
        Err(error) => warn!("SOCKS5 CONNECT failed for {remote_addr}: {error}"),
    }
}

async fn socks5_connect(proxy: &ProxyConfig, target: SocketAddr) -> io::Result<TcpStream> {
    let mut stream = TcpStream::connect((proxy.host.as_str(), proxy.port)).await?;
    stream.set_nodelay(true)?;
    stream.write_all(&[0x05, 0x01, 0x00]).await?;
    let mut greeting = [0u8; 2];
    stream.read_exact(&mut greeting).await?;
    if greeting != [0x05, 0x00] {
        return Err(io::Error::new(io::ErrorKind::PermissionDenied, "SOCKS5 no-auth rejected"));
    }

    let mut request = Vec::with_capacity(22);
    request.extend_from_slice(&[0x05, 0x01, 0x00]);
    match target.ip() {
        IpAddr::V4(address) => {
            request.push(0x01);
            request.extend_from_slice(&address.octets());
        }
        IpAddr::V6(address) => {
            request.push(0x04);
            request.extend_from_slice(&address.octets());
        }
    }
    request.extend_from_slice(&target.port().to_be_bytes());
    stream.write_all(&request).await?;

    let mut response = [0u8; 4];
    stream.read_exact(&mut response).await?;
    if response[0] != 0x05 || response[1] != 0x00 {
        return Err(io::Error::new(
            io::ErrorKind::ConnectionRefused,
            format!("SOCKS5 CONNECT rejected with status {}", response[1]),
        ));
    }

    match response[3] {
        0x01 => {
            let mut rest = [0u8; 6];
            stream.read_exact(&mut rest).await?;
        }
        0x03 => {
            let mut length = [0u8; 1];
            stream.read_exact(&mut length).await?;
            let mut rest = vec![0u8; length[0] as usize + 2];
            stream.read_exact(&mut rest).await?;
        }
        0x04 => {
            let mut rest = [0u8; 18];
            stream.read_exact(&mut rest).await?;
        }
        value => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("SOCKS5 returned unknown address type {value}"),
            ));
        }
    }
    Ok(stream)
}

fn parse_dns_packet(packet: &[u8]) -> Option<DnsPacket> {
    if packet.len() < 28 || (packet[0] >> 4) != 4 || packet[9] != 17 {
        return None;
    }
    let header_length = ((packet[0] & 0x0f) as usize) * 4;
    if header_length < 20 || packet.len() < header_length + 8 {
        return None;
    }
    let fragment = u16::from_be_bytes([packet[6], packet[7]]);
    if fragment & 0x1fff != 0 {
        return None;
    }
    let total_length = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    let udp_length = u16::from_be_bytes([packet[header_length + 4], packet[header_length + 5]]) as usize;
    if udp_length < 8 || total_length < header_length + 8 {
        return None;
    }
    let source_port = u16::from_be_bytes([packet[header_length], packet[header_length + 1]]);
    let destination_port = u16::from_be_bytes([packet[header_length + 2], packet[header_length + 3]]);
    if destination_port != 53 {
        return None;
    }
    let start = header_length + 8;
    let end = (header_length + udp_length).min(total_length).min(packet.len());
    if end <= start {
        return None;
    }
    Some(DnsPacket {
        source_ip: Ipv4Addr::new(packet[12], packet[13], packet[14], packet[15]),
        destination_ip: Ipv4Addr::new(packet[16], packet[17], packet[18], packet[19]),
        source_port,
        payload: packet[start..end].to_vec(),
    })
}

fn is_ipv4_udp(packet: &[u8]) -> bool {
    packet.len() >= 20 && (packet[0] >> 4) == 4 && packet[9] == 17
}

fn udp_destination_port_ipv4(packet: &[u8]) -> Option<u16> {
    if packet.len() < 28 || (packet[0] >> 4) != 4 || packet[9] != 17 {
        return None;
    }
    let header_length = ((packet[0] & 0x0f) as usize) * 4;
    if header_length < 20 || packet.len() < header_length + 8 {
        return None;
    }
    let fragment = u16::from_be_bytes([packet[6], packet[7]]);
    if fragment & 0x1fff != 0 {
        return None;
    }
    let total_length = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    if total_length < header_length + 8 || packet.len() < header_length + 8 {
        return None;
    }
    Some(u16::from_be_bytes([
        packet[header_length + 2],
        packet[header_length + 3],
    ]))
}

fn build_udp_port_unreachable(packet: &[u8]) -> Option<Vec<u8>> {
    if udp_destination_port_ipv4(packet) != Some(443) {
        return None;
    }
    let header_length = ((packet[0] & 0x0f) as usize) * 4;
    let original_length = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    let quote_length = original_length.min(header_length + 8);
    if packet.len() < quote_length || quote_length < header_length + 8 {
        return None;
    }

    let original_source = Ipv4Addr::new(packet[12], packet[13], packet[14], packet[15]);
    let original_destination = Ipv4Addr::new(packet[16], packet[17], packet[18], packet[19]);
    if original_source.is_unspecified()
        || original_source.is_multicast()
        || original_source == Ipv4Addr::BROADCAST
        || original_destination.is_multicast()
        || original_destination == Ipv4Addr::BROADCAST
    {
        return None;
    }

    // ICMP Destination Unreachable / Port Unreachable (Type 3, Code 3).
    let icmp_length = 8 + quote_length;
    let total_length = 20 + icmp_length;
    if total_length > u16::MAX as usize {
        return None;
    }

    let mut reply = vec![0u8; total_length];
    reply[0] = 0x45;
    reply[2..4].copy_from_slice(&(total_length as u16).to_be_bytes());
    reply[6..8].copy_from_slice(&0x4000u16.to_be_bytes());
    reply[8] = 64;
    reply[9] = 1; // ICMP
    reply[12..16].copy_from_slice(&original_destination.octets());
    reply[16..20].copy_from_slice(&original_source.octets());

    let icmp_offset = 20;
    reply[icmp_offset] = 3;
    reply[icmp_offset + 1] = 3;
    reply[icmp_offset + 8..].copy_from_slice(&packet[..quote_length]);

    let icmp_checksum = ipv4_checksum(&reply[icmp_offset..]);
    reply[icmp_offset + 2..icmp_offset + 4]
        .copy_from_slice(&icmp_checksum.to_be_bytes());
    let ip_checksum = ipv4_checksum(&reply[..20]);
    reply[10..12].copy_from_slice(&ip_checksum.to_be_bytes());
    Some(reply)
}

fn build_dns_reply(query: &DnsPacket, payload: &[u8]) -> Vec<u8> {
    let udp_length = 8 + payload.len();
    let total_length = 20 + udp_length;
    let mut packet = vec![0u8; total_length];
    packet[0] = 0x45;
    packet[2..4].copy_from_slice(&(total_length as u16).to_be_bytes());
    packet[6..8].copy_from_slice(&0x4000u16.to_be_bytes());
    packet[8] = 64;
    packet[9] = 17;
    packet[12..16].copy_from_slice(&query.destination_ip.octets());
    packet[16..20].copy_from_slice(&query.source_ip.octets());
    let checksum = ipv4_checksum(&packet[..20]);
    packet[10..12].copy_from_slice(&checksum.to_be_bytes());
    packet[20..22].copy_from_slice(&53u16.to_be_bytes());
    packet[22..24].copy_from_slice(&query.source_port.to_be_bytes());
    packet[24..26].copy_from_slice(&(udp_length as u16).to_be_bytes());
    packet[28..].copy_from_slice(payload);
    packet
}


#[cfg(test)]
mod tests {
    use super::*;

    fn udp_packet(destination_port: u16) -> Vec<u8> {
        let mut packet = vec![0u8; 20 + 8 + 12];
        packet[0] = 0x45;
        let total = packet.len() as u16;
        packet[2..4].copy_from_slice(&total.to_be_bytes());
        packet[8] = 64;
        packet[9] = 17;
        packet[12..16].copy_from_slice(&[10, 8, 0, 2]);
        packet[16..20].copy_from_slice(&[142, 250, 72, 14]);
        packet[20..22].copy_from_slice(&53000u16.to_be_bytes());
        packet[22..24].copy_from_slice(&destination_port.to_be_bytes());
        packet[24..26].copy_from_slice(&20u16.to_be_bytes());
        packet[28..].copy_from_slice(b"test-payload");
        let checksum = ipv4_checksum(&packet[..20]);
        packet[10..12].copy_from_slice(&checksum.to_be_bytes());
        packet
    }

    #[test]
    fn identifies_udp_443_for_quic_fallback() {
        let packet = udp_packet(443);
        assert!(is_ipv4_udp(&packet));
        assert_eq!(udp_destination_port_ipv4(&packet), Some(443));
    }

    #[test]
    fn does_not_send_port_unreachable_for_dns_or_other_udp() {
        assert_eq!(build_udp_port_unreachable(&udp_packet(53)), None);
        assert_eq!(build_udp_port_unreachable(&udp_packet(123)), None);
    }

    #[test]
    fn builds_valid_icmp_port_unreachable_for_quic() {
        let original = udp_packet(443);
        let reply = build_udp_port_unreachable(&original).expect("ICMP response expected");
        assert_eq!(reply[9], 1); // ICMP protocol
        assert_eq!(reply[20], 3); // Destination Unreachable
        assert_eq!(reply[21], 3); // Port Unreachable
        assert_eq!(ipv4_checksum(&reply[..20]), 0);
        assert_eq!(ipv4_checksum(&reply[20..]), 0);
        assert_eq!(&reply[28..], &original[..28]);
    }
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

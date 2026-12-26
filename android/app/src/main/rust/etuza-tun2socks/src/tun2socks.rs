use futures::{SinkExt, StreamExt};
use log::{error, info, warn};
use netstack_smoltcp::{AnyIpPktFrame, StackBuilder};
use parking_lot::Mutex;
use reqwest::Client;
use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::os::fd::{IntoRawFd, OwnedFd, RawFd};
use std::os::raw::c_void;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc as std_mpsc;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot, OnceCell, Semaphore};

static RUNNING: AtomicBool = AtomicBool::new(false);
static SHUTDOWN: Mutex<Option<oneshot::Sender<()>>> = Mutex::new(None);
static UPLOAD_BYTES: AtomicU64 = AtomicU64::new(0);
static DOWNLOAD_BYTES: AtomicU64 = AtomicU64::new(0);
static QUIC_UDP_REJECTIONS: AtomicU64 = AtomicU64::new(0);

const DNS_WORKERS: usize = 20;
const DNS_WORK_CHANNEL_CAPACITY: usize = 50;
const DNS_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(40);
const DNS_POOL_IDLE_TTL: Duration = Duration::from_secs(300);
const DNS_METRICS_INTERVAL: Duration = Duration::from_secs(60);
const DNS_ADAPTIVE_MIN: usize = 4;
const DNS_ADAPTIVE_MAX: usize = DNS_WORKERS;
const DNS_KEEPALIVE_QUERY: [u8; 17] = [
    0x00, 0x00, // ID
    0x01, 0x00, // standard recursive query
    0x00, 0x01, // one question
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // no answers/authority/additional
    0x00,       // root name
    0x00, 0x01, // A
    0x00, 0x01, // IN
];

#[derive(Clone)]
struct ProxyConfig {
    host: String,
    port: u16,
    dns_over_https: bool,
    doh_client: Option<Client>,
    persistent_dns_pool: bool,
    // Reuse persistent SSH direct-tcpip streams for DNS-over-TCP instead
    // opening a brand-new SOCKS/SSH channel for every DNS query.
    dns_pools: Arc<tokio::sync::Mutex<HashMap<Ipv4Addr, Arc<DnsWorkerPool>>>>,
    // Coalesce only identical in-flight DNS questions. Each client transaction ID
    // is restored on the copied response; no DNS answer cache is retained.
    dns_inflight: Arc<tokio::sync::Mutex<HashMap<Vec<u8>, Arc<OnceCell<Result<Vec<u8>, String>>>>>>,
    metrics: Arc<DnsMetrics>,
    adaptive_concurrency: Arc<AdaptiveDnsConcurrency>,
}

struct DnsWorkerPool {
    connections: Vec<tokio::sync::Mutex<Option<TcpStream>>>,
    next: AtomicUsize,
    last_used_at_ms: AtomicU64,
}

impl DnsWorkerPool {
    fn new() -> Self {
        Self {
            connections: (0..5).map(|_| tokio::sync::Mutex::new(None)).collect(),
            next: AtomicUsize::new(0),
            last_used_at_ms: AtomicU64::new(now_epoch_ms()),
        }
    }

    fn touch(&self) {
        self.last_used_at_ms.store(now_epoch_ms(), Ordering::Relaxed);
    }
}

#[derive(Default)]
struct DnsMetrics {
    queries: AtomicU64,
    succeeded: AtomicU64,
    failed: AtomicU64,
    coalesced: AtomicU64,
    primary_failures: AtomicU64,
    fallback_attempts: AtomicU64,
    fallback_succeeded: AtomicU64,
    keepalive_succeeded: AtomicU64,
    keepalive_failed: AtomicU64,
    pools_cleaned: AtomicU64,
}

struct AdaptiveDnsConcurrency {
    enabled: bool,
    limit: AtomicUsize,
    active: AtomicUsize,
    success_streak: AtomicUsize,
    failure_streak: AtomicUsize,
}

impl AdaptiveDnsConcurrency {
    fn new(enabled: bool) -> Self {
        Self {
            enabled,
            limit: AtomicUsize::new(DNS_ADAPTIVE_MAX),
            active: AtomicUsize::new(0),
            success_streak: AtomicUsize::new(0),
            failure_streak: AtomicUsize::new(0),
        }
    }

    async fn acquire_slot(&self) {
        loop {
            let active = self.active.load(Ordering::Acquire);
            let limit = self.limit.load(Ordering::Acquire).clamp(DNS_ADAPTIVE_MIN, DNS_ADAPTIVE_MAX);
            if active < limit
                && self.active.compare_exchange(active, active + 1, Ordering::AcqRel, Ordering::Relaxed).is_ok()
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    fn release_slot(&self) {
        self.active.fetch_sub(1, Ordering::AcqRel);
    }

    fn observe_result(&self, succeeded: bool) {
        if !self.enabled {
            return;
        }
        if succeeded {
            self.failure_streak.store(0, Ordering::Relaxed);
            if self.success_streak.fetch_add(1, Ordering::Relaxed) + 1 >= 8 {
                self.success_streak.store(0, Ordering::Relaxed);
                let _ = self.limit.fetch_update(Ordering::AcqRel, Ordering::Relaxed, |value| {
                    Some((value + 1).min(DNS_ADAPTIVE_MAX))
                });
            }
        } else {
            self.success_streak.store(0, Ordering::Relaxed);
            if self.failure_streak.fetch_add(1, Ordering::Relaxed) + 1 >= 2 {
                self.failure_streak.store(0, Ordering::Relaxed);
                let _ = self.limit.fetch_update(Ordering::AcqRel, Ordering::Relaxed, |value| {
                    Some(value.saturating_sub(2).max(DNS_ADAPTIVE_MIN))
                });
            }
        }
    }

    fn active(&self) -> usize {
        self.active.load(Ordering::Relaxed)
    }

    fn limit(&self) -> usize {
        self.limit.load(Ordering::Relaxed)
    }
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

#[derive(Clone)]
struct DnsPacket {
    source_ip: Ipv4Addr,
    destination_ip: Ipv4Addr,
    source_port: u16,
    payload: Vec<u8>,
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
    dns_over_https: bool,
    slipstream_ssh: bool,
) -> Result<(), String> {
    // The duplicated TUN descriptor is transferred to Rust and always closed here.
    if RUNNING.swap(true, Ordering::SeqCst) {
        return Err("Rust TUN engine is already running".into());
    }

    UPLOAD_BYTES.store(0, Ordering::Relaxed);
    DOWNLOAD_BYTES.store(0, Ordering::Relaxed);
    QUIC_UDP_REJECTIONS.store(0, Ordering::Relaxed);

    if proxy_host.trim().is_empty() || proxy_port == 0 || !(576..=1500).contains(&mtu) {
        RUNNING.store(false, Ordering::SeqCst);
        return Err("Invalid TUN or SOCKS5 settings".into());
    }

    // Build the DoH client before taking ownership of the duplicated TUN descriptor.
    // If proxy/client setup fails, OwnedFd is still dropped normally and RUNNING is reset.
    let doh_client = if dns_over_https {
        let proxy_url = format!("socks5h://{}:{}", proxy_host, proxy_port);
        let socks_proxy = match reqwest::Proxy::all(proxy_url) {
            Ok(proxy) => proxy,
            Err(error) => {
                RUNNING.store(false, Ordering::SeqCst);
                return Err(format!("Could not configure DNS-over-HTTPS SOCKS5 proxy: {error}"));
            }
        };
        match reqwest::Client::builder()
            .proxy(socks_proxy)
            .connect_timeout(Duration::from_secs(8))
            .timeout(Duration::from_secs(12))
            .pool_max_idle_per_host(4)
            .build()
        {
            Ok(client) => Some(client),
            Err(error) => {
                RUNNING.store(false, Ordering::SeqCst);
                return Err(format!("Could not create DNS-over-HTTPS client: {error}"));
            }
        }
    } else {
        None
    };
    let proxy = ProxyConfig {
        host: proxy_host,
        port: proxy_port,
        dns_over_https,
        doh_client,
        persistent_dns_pool: slipstream_ssh,
        dns_pools: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
        dns_inflight: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
        metrics: Arc::new(DnsMetrics::default()),
        adaptive_concurrency: Arc::new(AdaptiveDnsConcurrency::new(slipstream_ssh)),
    };

    let raw_fd = fd.into_raw_fd();
    unsafe {
        let flags = libc::fcntl(raw_fd, libc::F_GETFL);
        if flags >= 0 {
            let _ = libc::fcntl(raw_fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
    }
    let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
    let (started_tx, started_rx) = std_mpsc::sync_channel::<Result<(), String>>(1);
    let task_started_tx = started_tx.clone();
    *SHUTDOWN.lock() = Some(shutdown_tx);

    runtime.spawn(async move {
        let result = run_tun2socks(raw_fd, mtu, proxy, slipstream_ssh, shutdown_rx, started_tx).await;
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
    slipstream_ssh: bool,
    shutdown_rx: oneshot::Receiver<()>,
    started_tx: std_mpsc::SyncSender<Result<(), String>>,
) -> io::Result<()> {
    info!("Building Rust TUN stack (MTU from Android VpnService)");
    // smoltcp's default per-flow TCP windows are about 320 KiB. That can cap
    // throughput on a high-RTT DNS tunnel. Raise the window only for Slipstream+SSH;
    // DNSTT keeps the exact historical default to avoid changing its behavior.
    let tcp_window_size = if slipstream_ssh { 2 * 1024 * 1024 } else { 0x3FFF * 20 };
    let relay_copy_buffer_size = if slipstream_ssh { 64 * 1024 } else { 16 * 1024 };
    info!(
        "TUN TCP tuning: mode={}, per-direction window={} KiB, relay copy buffer={} KiB",
        if slipstream_ssh { "Slipstream+SSH" } else { "legacy/DNSTT" },
        tcp_window_size / 1024,
        relay_copy_buffer_size / 1024
    );
    let (mut stack, tcp_runner, _udp_socket, tcp_listener) = StackBuilder::default()
        .enable_tcp(true)
        .enable_udp(false)
        .tcp_recv_buffer_size(tcp_window_size as u32)
        .tcp_send_buffer_size(tcp_window_size as u32)
        .mtu(mtu)
        .build()?;

    let tcp_runner = tcp_runner.ok_or_else(|| io::Error::other("TUN stack has no TCP runner"))?;
    let mut tcp_listener = tcp_listener.ok_or_else(|| io::Error::other("TUN stack has no TCP listener"))?;

    let (ingress_tx, mut ingress_rx) = mpsc::channel::<AnyIpPktFrame>(256);
    let (egress_tx, mut egress_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let (dns_tx, mut dns_rx) = mpsc::channel::<DnsPacket>(DNS_WORK_CHANNEL_CAPACITY);

    // Keep at most 20 DNS exchanges active and buffer no more than 50 queued queries.
    let dns_keepalive_task = if proxy.persistent_dns_pool {
        Some(tokio::spawn(maintain_dns_workers(proxy.clone())))
    } else {
        None
    };
    let dns_proxy = proxy.clone();
    let dns_egress = egress_tx.clone();
    let dns_workers_task = tokio::spawn(async move {
        let worker_count = if dns_proxy.dns_over_https { 4 } else { DNS_WORKERS };
        let semaphore = Arc::new(Semaphore::new(worker_count));
        while let Some(dns) = dns_rx.recv().await {
            let permit = match semaphore.clone().acquire_owned().await {
                Ok(permit) => permit,
                Err(_) => break,
            };
            let proxy = dns_proxy.clone();
            let output = dns_egress.clone();
            tokio::spawn(async move {
                let _permit = permit;
                proxy.adaptive_concurrency.acquire_slot().await;
                let result = if proxy.persistent_dns_pool {
                    proxy.metrics.queries.fetch_add(1, Ordering::Relaxed);
                    forward_dns_coalesced(&proxy, &dns).await
                } else {
                    // DNSTT retains its original one-query/one-connection DNS path.
                    forward_dns(&proxy, &dns).await
                };
                proxy.adaptive_concurrency.release_slot();
                if proxy.persistent_dns_pool {
                    if result.is_ok() {
                        proxy.metrics.succeeded.fetch_add(1, Ordering::Relaxed);
                    } else {
                        proxy.metrics.failed.fetch_add(1, Ordering::Relaxed);
                    }
                    proxy.adaptive_concurrency.observe_result(result.is_ok());
                }
                match result {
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
                relay_tcp_stream(stream, local_addr, remote_addr, proxy, relay_copy_buffer_size).await;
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

    // Only Slipstream+SSH enables this assist. DNSTT keeps its original packet path.
    let quic_fallback_egress = egress_tx.clone();
    let quic_fallback_enabled = slipstream_ssh;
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

                // QUIC/HTTP3 uses UDP/443. This TCP-only tunnel cannot relay it,
                // so return an explicit ICMP Port Unreachable instead of silently
                // black-holing the packet. Compatible clients can then retry HTTPS/TCP.
                if quic_fallback_enabled
                    && etuza_tunnel_core::packet::udp_destination_port(packet) == Some(443)
                {
                    if let Some(rejection) = build_quic_udp_rejection(packet) {
                        let count = QUIC_UDP_REJECTIONS.fetch_add(1, Ordering::Relaxed) + 1;
                        if count == 1 || count % 256 == 0 {
                            info!(
                                "Slipstream+SSH QUIC fallback returned ICMP Port Unreachable for UDP/443 (count={count})"
                            );
                        }
                        let _ = quic_fallback_egress.send(rejection);
                        continue;
                    }
                }

                // Other UDP remains unsupported by this TCP-only SOCKS5 path.
                if is_ipv4_udp(packet) {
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
    if proxy.dns_over_https {
        info!("Rust TUN stack ready: TCP via local SOCKS5; app DNS via DNS-over-HTTPS over SSH SOCKS5/443");
    } else {
        info!("Rust TUN stack ready: TCP via local SOCKS5; app DNS via DNS-over-TCP over SSH SOCKS5");
    }

    tokio::select! {
        _ = reader_task => info!("TUN descriptor reader finished"),
        _ = shutdown_rx => info!("Rust TUN shutdown requested"),
    }

    RUNNING.store(false, Ordering::SeqCst);
    runner_task.abort();
    dns_workers_task.abort();
    if let Some(task) = dns_keepalive_task {
        task.abort();
    }
    stack_task.abort();
    tcp_task.abort();
    writer_task.abort();
    Ok(())
}

async fn copy_and_count<R, W>(
    reader: &mut R,
    writer: &mut W,
    counter: &'static AtomicU64,
    buffer_size: usize,
) -> io::Result<u64>
where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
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

async fn relay_tcp_stream(
    mut tun_stream: netstack_smoltcp::TcpStream,
    local_addr: SocketAddr,
    remote_addr: SocketAddr,
    proxy: ProxyConfig,
    copy_buffer_size: usize,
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
                copy_and_count(&mut tun_reader, &mut upstream_writer, &UPLOAD_BYTES, copy_buffer_size),
                copy_and_count(&mut upstream_reader, &mut tun_writer, &DOWNLOAD_BYTES, copy_buffer_size),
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

fn dns_coalescing_key(dns: &DnsPacket) -> Vec<u8> {
    let mut key = Vec::with_capacity(4 + dns.payload.len());
    key.extend_from_slice(&dns.destination_ip.octets());
    key.extend_from_slice(&dns.payload);
    if key.len() >= 6 {
        // The first two DNS payload bytes are the transaction ID. Exclude them
        // so equivalent questions from different app sockets share one exchange.
        key[4] = 0;
        key[5] = 0;
    }
    key
}

async fn forward_dns_coalesced(proxy: &ProxyConfig, dns: &DnsPacket) -> io::Result<Vec<u8>> {
    if !proxy.persistent_dns_pool || dns.payload.len() < 12 {
        return forward_dns(proxy, dns).await;
    }

    let key = dns_coalescing_key(dns);
    let cell = {
        let mut inflight = proxy.dns_inflight.lock().await;
        match inflight.get(&key) {
            Some(existing) => {
                proxy.metrics.coalesced.fetch_add(1, Ordering::Relaxed);
                existing.clone()
            }
            None => {
                let cell = Arc::new(OnceCell::new());
                inflight.insert(key.clone(), cell.clone());
                cell
            }
        }
    };

    let mut upstream_query = dns.clone();
    upstream_query.payload[0] = 0;
    upstream_query.payload[1] = 0;
    let shared_result = cell
        .get_or_init(|| async {
            forward_dns(proxy, &upstream_query)
                .await
                .map_err(|error| error.to_string())
        })
        .await
        .clone();

    let result = shared_result.map_err(|message| io::Error::other(message));
    let mut response = match result {
        Ok(response) => response,
        Err(error) => {
            let mut inflight = proxy.dns_inflight.lock().await;
            let same_cell = inflight.get(&key).map(|entry| Arc::ptr_eq(entry, &cell)).unwrap_or(false);
            if same_cell && Arc::strong_count(&cell) == 2 {
                inflight.remove(&key);
            }
            return Err(error);
        }
    };
    if response.len() < 2 {
        let mut inflight = proxy.dns_inflight.lock().await;
        let same_cell = inflight.get(&key).map(|entry| Arc::ptr_eq(entry, &cell)).unwrap_or(false);
        if same_cell && Arc::strong_count(&cell) == 2 {
            inflight.remove(&key);
        }
        return Err(io::Error::new(io::ErrorKind::InvalidData, "DNS response is too short to contain a transaction ID"));
    }
    response[0] = dns.payload[0];
    response[1] = dns.payload[1];

    // Retain a shared result only while concurrent callers still hold it.
    // Later identical queries always perform a fresh upstream lookup.
    let mut inflight = proxy.dns_inflight.lock().await;
    let same_cell = inflight.get(&key).map(|entry| Arc::ptr_eq(entry, &cell)).unwrap_or(false);
    if same_cell && Arc::strong_count(&cell) == 2 {
        inflight.remove(&key);
    }
    Ok(response)
}

async fn forward_dns(proxy: &ProxyConfig, dns: &DnsPacket) -> io::Result<Vec<u8>> {
    if proxy.dns_over_https {
        match forward_dns_over_https(proxy, dns).await {
            Ok(response) => return Ok(response),
            Err(error) => warn!("DNS-over-HTTPS failed; trying DNS-over-TCP fallback: {error}"),
        }
    }

    let primary_result = forward_dns_over_tcp_with_timeout(proxy, dns).await;
    if !proxy.persistent_dns_pool {
        // Keep DNSTT and non-Slipstream DNS forwarding on the original single-resolver path.
        return primary_result;
    }

    match primary_result {
        Ok(response) => Ok(response),
        Err(primary_error) => {
            // Slipstream+SSH uses Google DNS first and the requested Halotel resolver
            // only when the primary DNS-over-TCP exchange fails or times out.
            proxy.metrics.primary_failures.fetch_add(1, Ordering::Relaxed);
            let fallback_ip = Ipv4Addr::new(169, 255, 187, 57);
            if dns.destination_ip == fallback_ip {
                return Err(primary_error);
            }
            proxy.metrics.fallback_attempts.fetch_add(1, Ordering::Relaxed);

            warn!(
                "Primary DNS resolver {}:53 failed; trying Slipstream fallback {}:53: {}",
                dns.destination_ip, fallback_ip, primary_error
            );
            let mut fallback_query = dns.clone();
            fallback_query.destination_ip = fallback_ip;

            match forward_dns_over_tcp_with_timeout(proxy, &fallback_query).await {
                Ok(response) => {
                    proxy.metrics.fallback_succeeded.fetch_add(1, Ordering::Relaxed);
                    info!("Slipstream DNS fallback succeeded via {fallback_ip}:53");
                    Ok(response)
                }
                Err(fallback_error) => Err(io::Error::new(
                    io::ErrorKind::Other,
                    format!(
                        "Primary DNS {}:53 failed: {}; fallback {}:53 failed: {}",
                        dns.destination_ip, primary_error, fallback_ip, fallback_error
                    ),
                )),
            }
        }
    }
}

async fn forward_dns_over_tcp_with_timeout(
    proxy: &ProxyConfig,
    dns: &DnsPacket,
) -> io::Result<Vec<u8>> {
    if !proxy.persistent_dns_pool {
        return forward_dns_over_tcp(proxy, dns).await;
    }

    match tokio::time::timeout(
        Duration::from_secs(5),
        forward_dns_over_tcp(proxy, dns),
    )
    .await
    {
        Ok(result) => result,
        Err(_) => {
            // A timed-out pooled stream may still have an incomplete DNS frame.
            // Remove this resolver's pool so the next query opens fresh SSH streams.
            proxy.dns_pools.lock().await.remove(&dns.destination_ip);
            Err(io::Error::new(
                io::ErrorKind::TimedOut,
                format!(
                    "DNS-over-TCP query to {}:53 timed out after 5 seconds",
                    dns.destination_ip
                ),
            ))
        }
    }
}

async fn forward_dns_over_https(proxy: &ProxyConfig, dns: &DnsPacket) -> io::Result<Vec<u8>> {
    let client = proxy.doh_client.as_ref().ok_or_else(|| {
        io::Error::new(io::ErrorKind::NotConnected, "DNS-over-HTTPS client is unavailable")
    })?;
    let response = client
        .post("https://dns.google/dns-query")
        .header(reqwest::header::CONTENT_TYPE, "application/dns-message")
        .header(reqwest::header::ACCEPT, "application/dns-message")
        .body(dns.payload.clone())
        .send()
        .await
        .map_err(|error| io::Error::other(format!("DNS-over-HTTPS request failed: {error}")))?;
    let status = response.status();
    if !status.is_success() {
        return Err(io::Error::other(format!("DNS-over-HTTPS returned HTTP {status}")));
    }
    let response = response
        .bytes()
        .await
        .map_err(|error| io::Error::other(format!("DNS-over-HTTPS response read failed: {error}")))?;
    if response.is_empty() || response.len() > u16::MAX as usize {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "DNS-over-HTTPS returned an invalid response size"));
    }
    UPLOAD_BYTES.fetch_add(dns.payload.len() as u64, Ordering::Relaxed);
    DOWNLOAD_BYTES.fetch_add(response.len() as u64, Ordering::Relaxed);
    info!("DNS-over-HTTPS succeeded through SSH SOCKS5 (HTTP {status}, {} bytes)", response.len());
    Ok(response.to_vec())
}

async fn maintain_dns_workers(proxy: ProxyConfig) {
    let mut last_metrics_report = tokio::time::Instant::now();
    loop {
        tokio::time::sleep(DNS_KEEPALIVE_INTERVAL).await;
        let pools = {
            let pools = proxy.dns_pools.lock().await;
            pools.values().cloned().collect::<Vec<_>>()
        };

        for pool in pools {
            for (index, connection) in pool.connections.iter().enumerate() {
                let mut slot = connection.lock().await;
                let Some(stream) = slot.as_mut() else {
                    continue;
                };

                let probe = tokio::time::timeout(Duration::from_secs(5), async {
                    stream.write_all(&(DNS_KEEPALIVE_QUERY.len() as u16).to_be_bytes()).await?;
                    stream.write_all(&DNS_KEEPALIVE_QUERY).await?;
                    stream.flush().await?;

                    let mut size = [0u8; 2];
                    stream.read_exact(&mut size).await?;
                    let response_length = u16::from_be_bytes(size) as usize;
                    if response_length == 0 {
                        return Err(io::Error::new(io::ErrorKind::InvalidData, "Empty DNS keepalive response"));
                    }
                    let mut response = vec![0u8; response_length];
                    stream.read_exact(&mut response).await?;
                    Ok::<(), io::Error>(())
                }).await;

                match probe {
                    Ok(Ok(())) => {
                        proxy.metrics.keepalive_succeeded.fetch_add(1, Ordering::Relaxed);
                    }
                    Ok(Err(error)) => {
                        proxy.metrics.keepalive_failed.fetch_add(1, Ordering::Relaxed);
                        warn!("DNS worker keepalive failed on slot {}: {}; worker will reconnect on demand", index + 1, error);
                        *slot = None;
                    }
                    Err(_) => {
                        proxy.metrics.keepalive_failed.fetch_add(1, Ordering::Relaxed);
                        warn!("DNS worker keepalive timed out on slot {}; worker will reconnect on demand", index + 1);
                        *slot = None;
                    }
                }
            }
        }

        // Expire resolver pools which have seen no DNS query for five minutes.
        // Query streams have a five-second timeout, so an idle pool cannot be
        // removed while a normal exchange is still active.
        let now = now_epoch_ms();
        let stale_pools = {
            let mut pools = proxy.dns_pools.lock().await;
            let stale_ips = pools
                .iter()
                .filter_map(|(ip, pool)| {
                    let idle_ms = now.saturating_sub(pool.last_used_at_ms.load(Ordering::Relaxed));
                    // One reference is owned by the map and one by the snapshot
                    // above. Any third reference means a query still holds this pool.
                    (idle_ms >= DNS_POOL_IDLE_TTL.as_millis() as u64
                        && Arc::strong_count(pool) == 2)
                        .then_some(*ip)
                })
                .collect::<Vec<_>>();
            stale_ips
                .into_iter()
                .filter_map(|ip| pools.remove(&ip).map(|pool| (ip, pool)))
                .collect::<Vec<_>>()
        };
        for (ip, pool) in stale_pools {
            for connection in &pool.connections {
                *connection.lock().await = None;
            }
            proxy.metrics.pools_cleaned.fetch_add(1, Ordering::Relaxed);
            info!("Removed idle Slipstream DNS connection pool for {ip}:53");
        }

        // In-flight coalescing entries should disappear as soon as their last
        // waiter exits. This also cleans entries left behind by cancelled requests.
        {
            let mut inflight = proxy.dns_inflight.lock().await;
            inflight.retain(|_, cell| Arc::strong_count(cell) > 1);
        }

        if last_metrics_report.elapsed() >= DNS_METRICS_INTERVAL {
            let pool_count = proxy.dns_pools.lock().await.len();
            let inflight_count = proxy.dns_inflight.lock().await.len();
            info!(
                "Slipstream DNS metrics: queries={}, ok={}, failed={}, coalesced={}, primary_failures={}, fallback={}/{}, keepalive_ok={}, keepalive_failed={}, pools_cleaned={}, pools={}, inflight={}, workers_active={}, adaptive_limit={}",
                proxy.metrics.queries.load(Ordering::Relaxed),
                proxy.metrics.succeeded.load(Ordering::Relaxed),
                proxy.metrics.failed.load(Ordering::Relaxed),
                proxy.metrics.coalesced.load(Ordering::Relaxed),
                proxy.metrics.primary_failures.load(Ordering::Relaxed),
                proxy.metrics.fallback_succeeded.load(Ordering::Relaxed),
                proxy.metrics.fallback_attempts.load(Ordering::Relaxed),
                proxy.metrics.keepalive_succeeded.load(Ordering::Relaxed),
                proxy.metrics.keepalive_failed.load(Ordering::Relaxed),
                proxy.metrics.pools_cleaned.load(Ordering::Relaxed),
                pool_count,
                inflight_count,
                proxy.adaptive_concurrency.active(),
                proxy.adaptive_concurrency.limit()
            );
            last_metrics_report = tokio::time::Instant::now();
        }
    }
}

async fn forward_dns_over_tcp(proxy: &ProxyConfig, dns: &DnsPacket) -> io::Result<Vec<u8>> {
    if !proxy.persistent_dns_pool {
        // Preserve the original one-shot DNS TCP connection for DNSTT and every
        // non-Slipstream mode. Persistent workers are Slipstream+SSH-only.
        let target = SocketAddr::new(IpAddr::V4(dns.destination_ip), 53);
        let mut stream = socks5_connect(proxy, target).await?;
        let length = u16::try_from(dns.payload.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "DNS packet too large"))?;
        stream.write_all(&length.to_be_bytes()).await?;
        stream.write_all(&dns.payload).await?;
        stream.flush().await?;

        let mut size = [0u8; 2];
        stream.read_exact(&mut size).await?;
        let response_length = u16::from_be_bytes(size) as usize;
        if response_length == 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Empty DNS response"));
        }
        let mut response = vec![0u8; response_length];
        stream.read_exact(&mut response).await?;
        UPLOAD_BYTES.fetch_add(dns.payload.len() as u64, Ordering::Relaxed);
        DOWNLOAD_BYTES.fetch_add(response.len() as u64, Ordering::Relaxed);
        return Ok(response);
    }

    let target_ip = dns.destination_ip;
    let pool = {
        let mut pools = proxy.dns_pools.lock().await;
        pools
            .entry(target_ip)
            .or_insert_with(|| Arc::new(DnsWorkerPool::new()))
            .clone()
    };
    pool.touch();
    let slot_index = pool.next.fetch_add(1, Ordering::Relaxed) % pool.connections.len();
    let target = SocketAddr::new(IpAddr::V4(target_ip), 53);
    let query_length = u16::try_from(dns.payload.len())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "DNS packet too large"))?;

    // Retry once with a fresh channel if an idle DNS TCP worker was closed by
    // the resolver or SSH server. A failed/partially-used stream is discarded.
    let mut last_error: Option<io::Error> = None;
    for attempt in 0..2 {
        let mut slot = pool.connections[slot_index].lock().await;
        if slot.is_none() {
            match socks5_connect(proxy, target).await {
                Ok(stream) => {
                    info!("DNS worker connected to {target} (slot {})", slot_index + 1);
                    *slot = Some(stream);
                }
                Err(error) => {
                    last_error = Some(error);
                    continue;
                }
            }
        }

        let exchange = async {
            let stream = slot.as_mut().expect("DNS worker stream was just initialized");
            stream.write_all(&query_length.to_be_bytes()).await?;
            stream.write_all(&dns.payload).await?;
            stream.flush().await?;

            let mut size = [0u8; 2];
            stream.read_exact(&mut size).await?;
            let response_length = u16::from_be_bytes(size) as usize;
            if response_length == 0 {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "Empty DNS response"));
            }
            let mut response = vec![0u8; response_length];
            stream.read_exact(&mut response).await?;
            Ok::<Vec<u8>, io::Error>(response)
        }
        .await;

        match exchange {
            Ok(response) => {
                UPLOAD_BYTES.fetch_add(dns.payload.len() as u64, Ordering::Relaxed);
                DOWNLOAD_BYTES.fetch_add(response.len() as u64, Ordering::Relaxed);
                return Ok(response);
            }
            Err(error) => {
                *slot = None;
                last_error = Some(error);
                if attempt == 0 {
                    warn!("DNS worker {} to {target} failed; reconnecting once", slot_index + 1);
                }
            }
        }
    }

    Err(last_error.unwrap_or_else(|| io::Error::new(
        io::ErrorKind::NotConnected,
        "No persistent DNS worker connection became available",
    )))
}

async fn socks5_connect(proxy: &ProxyConfig, target: SocketAddr) -> io::Result<TcpStream> {
    let mut stream = TcpStream::connect((proxy.host.as_str(), proxy.port)).await?;
    // Avoid Nagle delays only on Slipstream+SSH's local loopback relay.
    // DNSTT retains the original Tokio TCP socket defaults.
    if proxy.persistent_dns_pool {
        stream.set_nodelay(true)?;
    }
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


fn build_quic_udp_rejection(packet: &[u8]) -> Option<Vec<u8>> {
    match packet.first().copied()? >> 4 {
        4 => build_ipv4_udp_port_unreachable(packet),
        6 => build_ipv6_udp_port_unreachable(packet),
        _ => None,
    }
}

fn build_ipv4_udp_port_unreachable(packet: &[u8]) -> Option<Vec<u8>> {
    if packet.len() < 28 || (packet[0] >> 4) != 4 || packet[9] != 17 {
        return None;
    }

    let header_length = ((packet[0] & 0x0f) as usize) * 4;
    if header_length < 20 || packet.len() < header_length + 8 {
        return None;
    }

    let total_length = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    if total_length < header_length + 8 || packet.len() < total_length {
        return None;
    }

    // Avoid responding to fragmented UDP datagrams; the app can retry the flow.
    let fragment = u16::from_be_bytes([packet[6], packet[7]]);
    if fragment & 0x3fff != 0 {
        return None;
    }

    let udp_length = u16::from_be_bytes([
        packet[header_length + 4],
        packet[header_length + 5],
    ]) as usize;
    if udp_length < 8 || header_length + udp_length > total_length {
        return None;
    }

    let destination_port = u16::from_be_bytes([
        packet[header_length + 2],
        packet[header_length + 3],
    ]);
    if destination_port != 443 {
        return None;
    }

    let source = Ipv4Addr::new(packet[12], packet[13], packet[14], packet[15]);
    let destination = Ipv4Addr::new(packet[16], packet[17], packet[18], packet[19]);
    if source.is_unspecified()
        || source.is_multicast()
        || source == Ipv4Addr::BROADCAST
        || destination.is_multicast()
        || destination == Ipv4Addr::BROADCAST
    {
        return None;
    }

    // ICMPv4 Port Unreachable must quote the original IP header and 8 UDP bytes.
    let quote_length = header_length + 8;
    let icmp_length = 8 + quote_length;
    let mut icmp = vec![0u8; icmp_length];
    icmp[0] = 3; // Destination Unreachable
    icmp[1] = 3; // Port Unreachable
    icmp[8..].copy_from_slice(&packet[..quote_length]);
    let icmp_checksum = ipv4_checksum(&icmp);
    icmp[2..4].copy_from_slice(&icmp_checksum.to_be_bytes());

    let total_reply_length = 20 + icmp_length;
    let mut reply = vec![0u8; total_reply_length];
    reply[0] = 0x45;
    reply[2..4].copy_from_slice(&(total_reply_length as u16).to_be_bytes());
    reply[6..8].copy_from_slice(&0x4000u16.to_be_bytes());
    reply[8] = 64;
    reply[9] = 1; // ICMPv4
    reply[12..16].copy_from_slice(&destination.octets());
    reply[16..20].copy_from_slice(&source.octets());
    let header_checksum = ipv4_checksum(&reply[..20]);
    reply[10..12].copy_from_slice(&header_checksum.to_be_bytes());
    reply[20..].copy_from_slice(&icmp);
    Some(reply)
}

fn ipv6_udp_header_offset(packet: &[u8], packet_end: usize) -> Option<usize> {
    let mut next_header = packet[6];
    let mut offset = 40usize;

    // Walk common IPv6 extension headers without interpreting encrypted payloads.
    for _ in 0..8 {
        match next_header {
            17 => return Some(offset), // UDP
            0 | 43 | 60 | 135 | 139 | 140 => {
                if offset + 2 > packet_end {
                    return None;
                }
                next_header = packet[offset];
                let extension_length = (packet[offset + 1] as usize + 1) * 8;
                if extension_length < 8 || offset + extension_length > packet_end {
                    return None;
                }
                offset += extension_length;
            }
            44 => {
                if offset + 8 > packet_end {
                    return None;
                }
                let fragment = u16::from_be_bytes([packet[offset + 2], packet[offset + 3]]);
                // Do not generate errors for fragmented IPv6 packets.
                if fragment & 0xfff9 != 0 {
                    return None;
                }
                next_header = packet[offset];
                offset += 8;
            }
            51 => {
                if offset + 2 > packet_end {
                    return None;
                }
                next_header = packet[offset];
                let extension_length = (packet[offset + 1] as usize + 2) * 4;
                if extension_length < 8 || offset + extension_length > packet_end {
                    return None;
                }
                offset += extension_length;
            }
            _ => return None,
        }
    }

    None
}

fn build_ipv6_udp_port_unreachable(packet: &[u8]) -> Option<Vec<u8>> {
    if packet.len() < 48 || (packet[0] >> 4) != 6 {
        return None;
    }

    let payload_length = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    if payload_length == 0 {
        // IPv6 jumbograms are not used by normal app QUIC traffic.
        return None;
    }
    let packet_end = 40usize.checked_add(payload_length)?;
    if packet_end > packet.len() {
        return None;
    }

    let udp_offset = ipv6_udp_header_offset(packet, packet_end)?;
    if udp_offset + 8 > packet_end {
        return None;
    }

    let udp_length = u16::from_be_bytes([
        packet[udp_offset + 4],
        packet[udp_offset + 5],
    ]) as usize;
    if udp_length < 8 || udp_offset + udp_length > packet_end {
        return None;
    }

    let destination_port = u16::from_be_bytes([
        packet[udp_offset + 2],
        packet[udp_offset + 3],
    ]);
    if destination_port != 443 {
        return None;
    }

    let source_bytes: [u8; 16] = packet[8..24].try_into().ok()?;
    let destination_bytes: [u8; 16] = packet[24..40].try_into().ok()?;
    let source = Ipv6Addr::from(source_bytes);
    let destination = Ipv6Addr::from(destination_bytes);
    if source.is_unspecified() || source.is_multicast() || destination.is_multicast() {
        return None;
    }

    // Keep the ICMPv6 response within the IPv6 minimum MTU.
    let quote_length = packet_end.min(packet.len()).min(1232);
    if quote_length < udp_offset + 8 {
        return None;
    }

    let mut icmp = vec![0u8; 8 + quote_length];
    icmp[0] = 1; // Destination Unreachable
    icmp[1] = 4; // Port Unreachable
    icmp[8..].copy_from_slice(&packet[..quote_length]);

    let checksum = icmpv6_checksum(&destination, &source, &icmp);
    icmp[2..4].copy_from_slice(&checksum.to_be_bytes());

    let reply_payload_length = icmp.len();
    let mut reply = vec![0u8; 40 + reply_payload_length];
    reply[0] = 0x60;
    reply[4..6].copy_from_slice(&(reply_payload_length as u16).to_be_bytes());
    reply[6] = 58; // ICMPv6
    reply[7] = 64;
    reply[8..24].copy_from_slice(&destination.octets());
    reply[24..40].copy_from_slice(&source.octets());
    reply[40..].copy_from_slice(&icmp);
    Some(reply)
}

fn icmpv6_checksum(source: &Ipv6Addr, destination: &Ipv6Addr, payload: &[u8]) -> u16 {
    let mut sum = 0u64;
    checksum_add(&mut sum, &source.octets());
    checksum_add(&mut sum, &destination.octets());
    checksum_add(&mut sum, &(payload.len() as u32).to_be_bytes());
    checksum_add(&mut sum, &[0, 0, 0, 58]); // ICMPv6 Next Header
    checksum_add(&mut sum, payload);

    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

fn checksum_add(sum: &mut u64, bytes: &[u8]) {
    for chunk in bytes.chunks(2) {
        let word = if chunk.len() == 2 {
            u16::from_be_bytes([chunk[0], chunk[1]]) as u64
        } else {
            (chunk[0] as u64) << 8
        };
        *sum += word;
    }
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
mod resilience_tests {
    use super::*;

    fn query(destination_ip: Ipv4Addr, transaction_id: [u8; 2]) -> DnsPacket {
        let mut payload = vec![
            transaction_id[0], transaction_id[1], 0x01, 0x00, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x03, b'w', b'w', b'w', 0x06, b'g', b'o', b'o', b'g', b'l', b'e',
            0x03, b'c', b'o', b'm', 0x00, 0x00, 0x01, 0x00, 0x01,
        ];
        payload.shrink_to_fit();
        DnsPacket {
            source_ip: Ipv4Addr::new(10, 8, 0, 2),
            destination_ip,
            source_port: 53000,
            payload,
        }
    }

    #[test]
    fn dns_coalescing_key_ignores_transaction_id() {
        let resolver = Ipv4Addr::new(8, 8, 8, 8);
        let first = query(resolver, [0x12, 0x34]);
        let second = query(resolver, [0xab, 0xcd]);
        assert_eq!(dns_coalescing_key(&first), dns_coalescing_key(&second));
    }

    #[test]
    fn dns_coalescing_key_keeps_resolver_and_question_distinct() {
        let first = query(Ipv4Addr::new(8, 8, 8, 8), [0x12, 0x34]);
        let second = query(Ipv4Addr::new(169, 255, 187, 57), [0x12, 0x34]);
        assert_ne!(dns_coalescing_key(&first), dns_coalescing_key(&second));
    }

    fn udp_ipv4_packet(destination_port: u16) -> Vec<u8> {
        let mut packet = vec![0u8; 36];
        packet[0] = 0x45;
        let packet_length = packet.len() as u16;
        packet[2..4].copy_from_slice(&packet_length.to_be_bytes());
        packet[8] = 64;
        packet[9] = 17;
        packet[12..16].copy_from_slice(&[10, 8, 0, 2]);
        packet[16..20].copy_from_slice(&[157, 240, 1, 1]);
        packet[20..22].copy_from_slice(&53000u16.to_be_bytes());
        packet[22..24].copy_from_slice(&destination_port.to_be_bytes());
        packet[24..26].copy_from_slice(&16u16.to_be_bytes());
        packet[28..].copy_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
        let checksum = ipv4_checksum(&packet[..20]);
        packet[10..12].copy_from_slice(&checksum.to_be_bytes());
        packet
    }

    fn udp_ipv6_packet(destination_port: u16) -> Vec<u8> {
        let mut packet = vec![0u8; 56];
        packet[0] = 0x60;
        packet[4..6].copy_from_slice(&16u16.to_be_bytes());
        packet[6] = 17;
        packet[7] = 64;
        let source = Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1);
        let destination = Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 2);
        packet[8..24].copy_from_slice(&source.octets());
        packet[24..40].copy_from_slice(&destination.octets());
        packet[40..42].copy_from_slice(&53000u16.to_be_bytes());
        packet[42..44].copy_from_slice(&destination_port.to_be_bytes());
        packet[44..46].copy_from_slice(&16u16.to_be_bytes());
        packet[48..].copy_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
        packet
    }

    #[test]
    fn quic_fallback_returns_valid_ipv4_port_unreachable() {
        let original = udp_ipv4_packet(443);
        let reply = build_quic_udp_rejection(&original).expect("UDP/443 should be rejected");

        assert_eq!(reply[9], 1);
        assert_eq!(reply[20], 3);
        assert_eq!(reply[21], 3);
        assert_eq!(ipv4_checksum(&reply[..20]), 0);
        assert_eq!(ipv4_checksum(&reply[20..]), 0);
        assert_eq!(&reply[28..], &original[..28]);
    }

    #[test]
    fn quic_fallback_returns_valid_ipv6_port_unreachable() {
        let original = udp_ipv6_packet(443);
        let reply = build_quic_udp_rejection(&original).expect("IPv6 UDP/443 should be rejected");

        assert_eq!(reply[6], 58);
        assert_eq!(reply[40], 1);
        assert_eq!(reply[41], 4);
        let reply_source = Ipv6Addr::from(<[u8; 16]>::try_from(&reply[8..24]).unwrap());
        let reply_destination = Ipv6Addr::from(<[u8; 16]>::try_from(&reply[24..40]).unwrap());
        assert_eq!(icmpv6_checksum(&reply_source, &reply_destination, &reply[40..]), 0);
        assert_eq!(&reply[48..], &original[..]);
    }

    #[test]
    fn quic_fallback_does_not_intercept_dns_or_other_udp_ports() {
        assert!(build_quic_udp_rejection(&udp_ipv4_packet(53)).is_none());
        assert!(build_quic_udp_rejection(&udp_ipv4_packet(123)).is_none());
        assert!(build_quic_udp_rejection(&udp_ipv6_packet(53)).is_none());
    }

    #[test]
    fn adaptive_dns_limit_decreases_on_failures_and_recovers_gradually() {
        let controller = AdaptiveDnsConcurrency::new(true);
        assert_eq!(controller.limit(), DNS_ADAPTIVE_MAX);
        controller.observe_result(false);
        controller.observe_result(false);
        assert_eq!(controller.limit(), DNS_ADAPTIVE_MAX - 2);
        for _ in 0..8 {
            controller.observe_result(true);
        }
        assert_eq!(controller.limit(), DNS_ADAPTIVE_MAX - 1);
    }
}

//! C ABI bridge for Apple's NEPacketTunnelFlow.
//!
//! Swift owns NEPacketTunnelFlow and feeds Layer-3 packets through the
//! bounded input queue. The shared Rust packet engine processes TCP and
//! IPv4 DNS/53 through a pre-started local SOCKS5 endpoint. No iOS routes,
//! DNS servers or NetworkExtension settings are modified by this library.

use etuza_tunnel_core::{
    device::PacketDevice,
    packet_engine::{run_packet_engine, PacketEngineConfig, PacketEngineStats},
    TunnelProtocol,
};
use std::{
    ffi::{CStr, CString},
    os::raw::{c_char, c_int},
    panic::{catch_unwind, AssertUnwindSafe},
    ptr,
    slice,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver, SyncSender, TryRecvError, TrySendError},
        Arc, Mutex,
    },
    thread::{self, JoinHandle},
};
use tokio::sync::{oneshot, watch};
use std::time::Duration;
use etuza_tunnel_transport::{SshSocksTransport, SshTransportConfig};

const INPUT_QUEUE_CAPACITY: usize = 256;
const OUTPUT_QUEUE_CAPACITY: usize = 256;

struct FfiPacketDevice {
    input: Mutex<Receiver<Vec<u8>>>,
    output: SyncSender<Vec<u8>>,
    mtu: usize,
    stopped: AtomicBool,
}

impl PacketDevice for FfiPacketDevice {
    fn send_packet(&self, packet: &[u8]) -> Result<(), String> {
        if self.stopped.load(Ordering::Acquire) {
            return Err("iOS packet bridge is stopped".to_owned());
        }
        if packet.is_empty() || packet.len() > self.mtu || packet.len() > u16::MAX as usize {
            return Err("Packet length is outside the configured iOS MTU".to_owned());
        }
        match packet[0] >> 4 {
            4 | 6 => {}
            _ => return Err("Only IPv4 and IPv6 packets are accepted".to_owned()),
        }

        self.output
            .try_send(packet.to_vec())
            .map_err(|error| match error {
                TrySendError::Full(_) => "iOS packet output queue is full".to_owned(),
                TrySendError::Disconnected(_) => "iOS packet output queue is closed".to_owned(),
            })
    }

    fn try_receive_packet(&self) -> Result<Option<Vec<u8>>, String> {
        if self.stopped.load(Ordering::Acquire) {
            return Ok(None);
        }
        let input = self
            .input
            .lock()
            .map_err(|_| "iOS packet input queue lock is unavailable".to_owned())?;
        match input.try_recv() {
            Ok(packet) => Ok(Some(packet)),
            Err(TryRecvError::Empty) => Ok(None),
            Err(TryRecvError::Disconnected) => Ok(None),
        }
    }

    fn shutdown(&self) -> Result<(), String> {
        self.stopped.store(true, Ordering::Release);
        Ok(())
    }
}

pub struct EtuzaIosEngineHandle {
    input: SyncSender<Vec<u8>>,
    output: Mutex<Receiver<Vec<u8>>>,
    pending_output: Mutex<Option<Vec<u8>>>,
    shutdown: Mutex<Option<oneshot::Sender<()>>>,
    worker: Mutex<Option<JoinHandle<()>>>,
    stats: Arc<PacketEngineStats>,
    error: Arc<Mutex<Option<CString>>>,
    mtu: usize,
}

#[repr(C)]
pub struct EtuzaIosEngineStats {
    pub uploaded_bytes: u64,
    pub downloaded_bytes: u64,
    pub tcp_connections: u64,
    pub tcp_failures: u64,
    pub dns_queries: u64,
    pub dns_failures: u64,
    pub unsupported_udp_packets: u64,
}

fn set_error(target: &Arc<Mutex<Option<CString>>>, message: impl AsRef<str>) {
    let clean = message.as_ref().replace('\0', " ");
    if let Ok(mut current) = target.lock() {
        *current = CString::new(clean).ok();
    }
}

unsafe fn handle_ref<'a>(handle: *mut EtuzaIosEngineHandle) -> Result<&'a EtuzaIosEngineHandle, c_int> {
    handle.as_ref().ok_or(-1)
}

/// Start the shared TCP + DNS packet engine.
///
/// protocol: 0 = DNSTT + SSH, 1 = Slipstream + SSH.
/// The matching transport must already expose a local SOCKS5 endpoint.
/// Returns null for invalid arguments; retrieve a detailed error through
/// etuza_ios_engine_copy_error only after a valid handle has been returned.
#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_start(
    proxy_host: *const c_char,
    proxy_port: u16,
    mtu: u16,
    protocol: u8,
) -> *mut EtuzaIosEngineHandle {
    catch_unwind(AssertUnwindSafe(|| {
        if proxy_host.is_null() || proxy_port == 0 || !(576..=1500).contains(&mtu) {
            return ptr::null_mut();
        }
        let host = match CStr::from_ptr(proxy_host).to_str() {
            Ok(value) if !value.trim().is_empty() => value.trim().to_owned(),
            _ => return ptr::null_mut(),
        };
        let tunnel_protocol = match protocol {
            0 => TunnelProtocol::DnsttSsh,
            1 => TunnelProtocol::SlipstreamSsh,
            _ => return ptr::null_mut(),
        };
        let config = PacketEngineConfig {
            protocol: tunnel_protocol,
            proxy_host: host,
            proxy_port,
            mtu,
            slipstream_ssh: protocol == 1,
        };
        if config.validate().is_err() {
            return ptr::null_mut();
        }

        let (input_tx, input_rx) = mpsc::sync_channel(INPUT_QUEUE_CAPACITY);
        let (output_tx, output_rx) = mpsc::sync_channel(OUTPUT_QUEUE_CAPACITY);
        let (shutdown_tx, shutdown_rx) = oneshot::channel();
        let stats = Arc::new(PacketEngineStats::default());
        let error = Arc::new(Mutex::new(None));
        let device = Arc::new(FfiPacketDevice {
            input: Mutex::new(input_rx),
            output: output_tx,
            mtu: usize::from(mtu),
            stopped: AtomicBool::new(false),
        });

        let worker_stats = stats.clone();
        let worker_error = error.clone();
        let worker = thread::Builder::new()
            .name("etuza-ios-packet-engine".to_owned())
            .spawn(move || {
                let runtime = match tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .enable_all()
                    .build()
                {
                    Ok(runtime) => runtime,
                    Err(failure) => {
                        set_error(&worker_error, format!("Could not start Tokio runtime: {failure}"));
                        return;
                    }
                };

                if let Err(failure) = runtime.block_on(run_packet_engine(
                    device,
                    config,
                    worker_stats,
                    shutdown_rx,
                )) {
                    set_error(&worker_error, failure);
                }
            });

        let worker = match worker {
            Ok(worker) => worker,
            Err(failure) => {
                set_error(&error, format!("Could not start iOS packet worker: {failure}"));
                return ptr::null_mut();
            }
        };

        Box::into_raw(Box::new(EtuzaIosEngineHandle {
            input: input_tx,
            output: Mutex::new(output_rx),
            pending_output: Mutex::new(None),
            shutdown: Mutex::new(Some(shutdown_tx)),
            worker: Mutex::new(Some(worker)),
            stats,
            error,
            mtu: usize::from(mtu),
        }))
    }))
    .unwrap_or(ptr::null_mut())
}

/// Start the native iOS SSH + SOCKS5 transport and packet engine.
///
/// The DNS underlay client must already be running in this process and expose
/// its local TCP listener on 127.0.0.1:transport_port. SSH host-key pinning is
/// optional; a null or empty fingerprint preserves the existing login flow. protocol: 0 = DNSTT + SSH, 1 = Slipstream + SSH.
///
/// This function waits until SSH authentication and the packet-engine startup
/// have succeeded before returning a handle. It never sets Network Extension
/// routes; Swift does that only after this call succeeds.
#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_start_ssh(
    transport_port: u16,
    ssh_username: *const c_char,
    ssh_password: *const c_char,
    expected_host_key_sha256: *const c_char,
    mtu: u16,
    protocol: u8,
) -> *mut EtuzaIosEngineHandle {
    catch_unwind(AssertUnwindSafe(|| {
        if transport_port == 0
            || ssh_username.is_null()
            || ssh_password.is_null()
            || !(576..=1500).contains(&mtu)
        {
            return ptr::null_mut();
        }

        let username = match CStr::from_ptr(ssh_username).to_str() {
            Ok(value) if !value.trim().is_empty() => value.to_owned(),
            _ => return ptr::null_mut(),
        };
        let password = match CStr::from_ptr(ssh_password).to_str() {
            Ok(value) if !value.is_empty() => value.to_owned(),
            _ => return ptr::null_mut(),
        };
        let fingerprint = if expected_host_key_sha256.is_null() {
            String::new()
        } else {
            match CStr::from_ptr(expected_host_key_sha256).to_str() {
                Ok(value) if value.trim().is_empty() || value.starts_with("SHA256:") => value.trim().to_owned(),
                _ => return ptr::null_mut(),
            }
        };
        let tunnel_protocol = match protocol {
            0 => TunnelProtocol::DnsttSsh,
            1 => TunnelProtocol::SlipstreamSsh,
            _ => return ptr::null_mut(),
        };

        let config = PacketEngineConfig {
            protocol: tunnel_protocol,
            proxy_host: "127.0.0.1".to_owned(),
            proxy_port: 10880,
            mtu,
            slipstream_ssh: protocol == 1,
        };
        if config.validate().is_err() {
            return ptr::null_mut();
        }

        let (input_tx, input_rx) = mpsc::sync_channel(INPUT_QUEUE_CAPACITY);
        let (output_tx, output_rx) = mpsc::sync_channel(OUTPUT_QUEUE_CAPACITY);
        let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
        let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<(), String>>(1);
        let stats = Arc::new(PacketEngineStats::default());
        let error = Arc::new(Mutex::new(None));
        let device = Arc::new(FfiPacketDevice {
            input: Mutex::new(input_rx),
            output: output_tx,
            mtu: usize::from(mtu),
            stopped: AtomicBool::new(false),
        });

        let worker_stats = stats.clone();
        let worker_error = error.clone();
        let worker = match thread::Builder::new()
            .name("etuza-ios-ssh-packet-engine".to_owned())
            .spawn(move || {
                let runtime = match tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .enable_all()
                    .build()
                {
                    Ok(runtime) => runtime,
                    Err(failure) => {
                        let message = format!("Could not start iOS Tokio runtime: {failure}");
                        set_error(&worker_error, &message);
                        let _ = ready_tx.send(Err(message));
                        return;
                    }
                };

                runtime.block_on(async move {
                    let ssh_config = SshTransportConfig {
                        transport_host: "127.0.0.1".to_owned(),
                        transport_port,
                        ssh_username: username,
                        ssh_password: password,
                        expected_host_key_sha256: fingerprint,
                        socks_bind: "127.0.0.1:10880"
                            .parse()
                            .expect("valid loopback SOCKS5 address"),
                        keepalive_interval: Duration::from_secs(20),
                    };

                    let ssh = match SshSocksTransport::connect(ssh_config).await {
                        Ok(value) => value,
                        Err(failure) => {
                            set_error(&worker_error, &failure);
                            let _ = ready_tx.send(Err(failure));
                            return;
                        }
                    };

                    let engine_device = device;
                    let engine_config = config;
                    let engine_stats = worker_stats;
                    let engine_task = tokio::spawn(async move {
                        run_packet_engine(
                            engine_device,
                            engine_config,
                            engine_stats,
                            shutdown_rx,
                        )
                        .await
                    });

                    tokio::time::sleep(Duration::from_millis(150)).await;
                    if engine_task.is_finished() {
                        let message = match engine_task.await {
                            Ok(Err(failure)) => failure,
                            Ok(Ok(())) => "The iOS packet engine stopped during startup.".to_owned(),
                            Err(failure) => format!("The iOS packet engine task failed: {failure}"),
                        };
                        set_error(&worker_error, &message);
                        let _ = ready_tx.send(Err(message));
                        ssh.stop().await;
                        return;
                    }

                    let _ = ready_tx.send(Ok(()));
                    match engine_task.await {
                        Ok(Ok(())) => {}
                        Ok(Err(failure)) => set_error(&worker_error, failure),
                        Err(failure) => set_error(&worker_error, format!("The iOS packet engine task failed: {failure}")),
                    }
                    ssh.stop().await;
                });
            }) {
            Ok(worker) => worker,
            Err(failure) => {
                let message = format!("Could not create iOS tunnel worker: {failure}");
                set_error(&error, &message);
                return ptr::null_mut();
            }
        };

        match ready_rx.recv_timeout(Duration::from_secs(45)) {
            Ok(Ok(())) => Box::into_raw(Box::new(EtuzaIosEngineHandle {
                input: input_tx,
                output: Mutex::new(output_rx),
                pending_output: Mutex::new(None),
                shutdown: Mutex::new(Some(shutdown_tx)),
                worker: Mutex::new(Some(worker)),
                stats,
                error,
                mtu: usize::from(mtu),
            })),
            Ok(Err(failure)) => {
                let _ = shutdown_tx.send(());
                let _ = worker.join();
                set_error(&error, failure);
                ptr::null_mut()
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                let message = "Timed out waiting for the iOS SSH/SOCKS5 transport and packet engine to become ready.".to_owned();
                set_error(&error, &message);
                let _ = shutdown_tx.send(());
                let _ = worker.join();
                ptr::null_mut()
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                let message = "The iOS transport worker exited before reporting readiness.".to_owned();
                set_error(&error, &message);
                let _ = shutdown_tx.send(());
                let _ = worker.join();
                ptr::null_mut()
            }
        }
    }))
    .unwrap_or(ptr::null_mut())
}

/// Starts the native Slipstream QUIC client, SSH/SOCKS5 transport,
/// and the shared packet engine as one managed iOS session.
///
/// The function returns a handle only after Slipstream DNS/QUIC readiness,
/// optional SSH host-key pinning, SSH password authentication and packet-engine
/// startup have succeeded. It never launches a child process or changes routes.
#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_start_slipstream(
    resolver_host: *const c_char,
    resolver_port: u16,
    domain: *const c_char,
    keep_alive_interval: u16,
    congestion_control: *const c_char,
    authoritative_mode: u8,
    ssh_username: *const c_char,
    ssh_password: *const c_char,
    expected_host_key_sha256: *const c_char,
    mtu: u16,
) -> *mut EtuzaIosEngineHandle {
    catch_unwind(AssertUnwindSafe(|| {
        if resolver_host.is_null()
            || domain.is_null()
            || ssh_username.is_null()
            || ssh_password.is_null()
            || (authoritative_mode != 0 && authoritative_mode != 1)
            || resolver_port == 0
            || keep_alive_interval == 0
            || !(576..=1500).contains(&mtu)
        {
            return ptr::null_mut();
        }

        let resolver_value = match CStr::from_ptr(resolver_host).to_str() {
            Ok(value) if !value.trim().is_empty() => value.trim().to_owned(),
            _ => return ptr::null_mut(),
        };
        let domain_value = match CStr::from_ptr(domain).to_str() {
            Ok(value) if !value.trim().is_empty() => value.trim().to_owned(),
            _ => return ptr::null_mut(),
        };
        let username = match CStr::from_ptr(ssh_username).to_str() {
            Ok(value) if !value.trim().is_empty() => value.to_owned(),
            _ => return ptr::null_mut(),
        };
        let password = match CStr::from_ptr(ssh_password).to_str() {
            Ok(value) if !value.is_empty() => value.to_owned(),
            _ => return ptr::null_mut(),
        };
        let fingerprint = if expected_host_key_sha256.is_null() {
            String::new()
        } else {
            match CStr::from_ptr(expected_host_key_sha256).to_str() {
                Ok(value) if value.trim().is_empty() || value.starts_with("SHA256:") => value.trim().to_owned(),
                _ => return ptr::null_mut(),
            }
        };
        let congestion = if congestion_control.is_null() {
            String::new()
        } else {
            match CStr::from_ptr(congestion_control).to_str() {
                Ok(value) => value.trim().to_ascii_lowercase(),
                Err(_) => return ptr::null_mut(),
            }
        };
        if !congestion.is_empty() && !["auto", "bbr", "dcubic"].contains(&congestion.as_str()) {
            return ptr::null_mut();
        }

        let resolver = match slipstream_core::parse_host_port(
            &resolver_value,
            resolver_port,
            slipstream_core::AddressKind::Resolver,
        ) {
            Ok(value) => value,
            Err(_) => return ptr::null_mut(),
        };
        let resolver_mode = if authoritative_mode == 1 {
            slipstream_ffi::ResolverMode::Authoritative
        } else {
            slipstream_ffi::ResolverMode::Recursive
        };
        let resolver_spec = slipstream_ffi::ResolverSpec {
            resolver,
            mode: resolver_mode,
        };

        let (input_tx, input_rx) = mpsc::sync_channel(INPUT_QUEUE_CAPACITY);
        let (output_tx, output_rx) = mpsc::sync_channel(OUTPUT_QUEUE_CAPACITY);
        let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
        let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<(), String>>(1);
        let stats = Arc::new(PacketEngineStats::default());
        let error = Arc::new(Mutex::new(None));
        let device = Arc::new(FfiPacketDevice {
            input: Mutex::new(input_rx),
            output: output_tx,
            mtu: usize::from(mtu),
            stopped: AtomicBool::new(false),
        });

        let worker_stats = stats.clone();
        let worker_error = error.clone();
        let worker = match thread::Builder::new()
            .name("etuza-ios-slipstream-ssh-engine".to_owned())
            .spawn(move || {
                let runtime = match tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .enable_all()
                    .build()
                {
                    Ok(runtime) => runtime,
                    Err(failure) => {
                        let message = format!("Could not start iOS Tokio runtime: {failure}");
                        set_error(&worker_error, &message);
                        let _ = ready_tx.send(Err(message));
                        return;
                    }
                };

                let local_set = tokio::task::LocalSet::new();
                local_set.block_on(&runtime, async move {
                    let domain = match slipstream_core::normalize_domain(&domain_value) {
                        Ok(value) => value,
                        Err(failure) => {
                            let message = format!("Invalid Slipstream domain: {failure}");
                            set_error(&worker_error, &message);
                            let _ = ready_tx.send(Err(message));
                            return;
                        }
                    };

                    let (slipstream_stop_tx, slipstream_stop_rx) = watch::channel(false);
                    let (slipstream_ready_tx, slipstream_ready_rx) = oneshot::channel::<()>();
                    let slipstream_task = tokio::task::spawn_local(async move {
                        let resolvers = vec![resolver_spec];
                        let congestion_control = if congestion.is_empty() || congestion == "auto" {
                            None
                        } else {
                            Some(congestion.as_str())
                        };
                        let slipstream_config = slipstream_ffi::ClientConfig {
                            tcp_listen_host: "127.0.0.1",
                            tcp_listen_port: 2223,
                            resolvers: &resolvers,
                            domain: &domain,
                            cert: None,
                            congestion_control,
                            gso: false,
                            keep_alive_interval: usize::from(keep_alive_interval),
                            debug_poll: false,
                            debug_streams: false,
                        };
                        slipstream_client::runtime::run_client_with_shutdown(
                            &slipstream_config,
                            slipstream_stop_rx,
                            slipstream_ready_tx,
                        )
                        .await
                    });

                    match tokio::time::timeout(Duration::from_secs(45), slipstream_ready_rx).await {
                        Ok(Ok(())) => {}
                        Ok(Err(_)) => {
                            let result = slipstream_task.await;
                            let message = match result {
                                Ok(Ok(code)) => format!("Slipstream stopped before readiness (exit {code})."),
                                Ok(Err(failure)) => format!("Slipstream startup failed: {failure}"),
                                Err(failure) => format!("Slipstream startup task failed: {failure}"),
                            };
                            let _ = slipstream_stop_tx.send(true);
                            set_error(&worker_error, &message);
                            let _ = ready_tx.send(Err(message));
                            return;
                        }
                        Err(_) => {
                            let _ = slipstream_stop_tx.send(true);
                            let result = slipstream_task.await;
                            let detail = match result {
                                Ok(Err(failure)) => failure.to_string(),
                                Ok(Ok(_)) => "Slipstream exited during startup.".to_owned(),
                                Err(failure) => failure.to_string(),
                            };
                            let message = format!("Slipstream DNS/QUIC did not become ready: {detail}");
                            set_error(&worker_error, &message);
                            let _ = ready_tx.send(Err(message));
                            return;
                        }
                    }

                    let ssh_config = SshTransportConfig {
                        transport_host: "127.0.0.1".to_owned(),
                        transport_port: 2223,
                        ssh_username: username,
                        ssh_password: password,
                        expected_host_key_sha256: fingerprint,
                        socks_bind: "127.0.0.1:10880"
                            .parse()
                            .expect("valid loopback SOCKS5 address"),
                        keepalive_interval: Duration::from_secs(20),
                    };
                    let ssh = match SshSocksTransport::connect(ssh_config).await {
                        Ok(value) => value,
                        Err(failure) => {
                            let _ = slipstream_stop_tx.send(true);
                            let _ = slipstream_task.await;
                            set_error(&worker_error, &failure);
                            let _ = ready_tx.send(Err(failure));
                            return;
                        }
                    };

                    let packet_config = PacketEngineConfig {
                        protocol: TunnelProtocol::SlipstreamSsh,
                        proxy_host: "127.0.0.1".to_owned(),
                        proxy_port: 10880,
                        mtu,
                        slipstream_ssh: true,
                    };
                    let engine_device = device;
                    let engine_stats = worker_stats;
                    let engine_task = tokio::spawn(async move {
                        run_packet_engine(engine_device, packet_config, engine_stats, shutdown_rx).await
                    });

                    tokio::time::sleep(Duration::from_millis(150)).await;
                    if engine_task.is_finished() {
                        let message = match engine_task.await {
                            Ok(Err(failure)) => failure,
                            Ok(Ok(())) => "The iOS Slipstream packet engine stopped during startup.".to_owned(),
                            Err(failure) => format!("The iOS Slipstream packet engine task failed: {failure}"),
                        };
                        ssh.stop().await;
                        let _ = slipstream_stop_tx.send(true);
                        let _ = slipstream_task.await;
                        set_error(&worker_error, &message);
                        let _ = ready_tx.send(Err(message));
                        return;
                    }

                    let _ = ready_tx.send(Ok(()));
                    match engine_task.await {
                        Ok(Ok(())) => {}
                        Ok(Err(failure)) => set_error(&worker_error, failure),
                        Err(failure) => set_error(&worker_error, format!("The iOS Slipstream packet engine task failed: {failure}")),
                    }
                    ssh.stop().await;
                    let _ = slipstream_stop_tx.send(true);
                    match slipstream_task.await {
                        Ok(Ok(_)) => {}
                        Ok(Err(failure)) => set_error(&worker_error, format!("Slipstream shutdown reported: {failure}")),
                        Err(failure) => set_error(&worker_error, format!("Slipstream task join failed: {failure}")),
                    }
                });
            }) {
            Ok(worker) => worker,
            Err(failure) => {
                let message = format!("Could not create iOS Slipstream worker: {failure}");
                set_error(&error, &message);
                return ptr::null_mut();
            }
        };

        match ready_rx.recv_timeout(Duration::from_secs(75)) {
            Ok(Ok(())) => Box::into_raw(Box::new(EtuzaIosEngineHandle {
                input: input_tx,
                output: Mutex::new(output_rx),
                pending_output: Mutex::new(None),
                shutdown: Mutex::new(Some(shutdown_tx)),
                worker: Mutex::new(Some(worker)),
                stats,
                error,
                mtu: usize::from(mtu),
            })),
            Ok(Err(failure)) => {
                let _ = shutdown_tx.send(());
                let _ = worker.join();
                set_error(&error, failure);
                ptr::null_mut()
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                let message = "Timed out waiting for iOS Slipstream, SSH/SOCKS5 and packet engine readiness.".to_owned();
                set_error(&error, &message);
                let _ = shutdown_tx.send(());
                let _ = worker.join();
                ptr::null_mut()
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                let message = "The iOS Slipstream worker exited before reporting readiness.".to_owned();
                set_error(&error, &message);
                let _ = shutdown_tx.send(());
                let _ = worker.join();
                ptr::null_mut()
            }
        }
    }))
    .unwrap_or(ptr::null_mut())
}

/// Feed one IPv4 or IPv6 packet received by NEPacketTunnelFlow.
/// Returns 0 on success, -1 on invalid state/packet, and -2 when the input
/// queue is full. The caller must retry -2 after reading more output.
#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_push_packet(
    handle: *mut EtuzaIosEngineHandle,
    packet: *const u8,
    length: usize,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        let handle = match handle_ref(handle) {
            Ok(value) => value,
            Err(error) => return error,
        };
        if packet.is_null() || length == 0 || length > handle.mtu || length > u16::MAX as usize {
            return -1;
        }
        let bytes = slice::from_raw_parts(packet, length);
        match bytes[0] >> 4 {
            4 | 6 => {}
            _ => return -1,
        }
        match handle.input.try_send(bytes.to_vec()) {
            Ok(()) => 0,
            Err(TrySendError::Full(_)) => -2,
            Err(TrySendError::Disconnected(_)) => -1,
        }
    }))
    .unwrap_or(-1)
}

/// Read one packet produced by the Rust engine.
/// Returns 1 when a packet is copied, 0 when no packet is ready, -1 on error,
/// and -2 when the output buffer is too small (required length is returned).
#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_read_packet(
    handle: *mut EtuzaIosEngineHandle,
    buffer: *mut u8,
    capacity: usize,
    output_length: *mut usize,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        let handle = match handle_ref(handle) {
            Ok(value) => value,
            Err(error) => return error,
        };
        if buffer.is_null() || output_length.is_null() {
            return -1;
        }

        let mut pending = match handle.pending_output.lock() {
            Ok(value) => value,
            Err(_) => return -1,
        };

        if pending.is_none() {
            let receiver = match handle.output.lock() {
                Ok(value) => value,
                Err(_) => return -1,
            };
            match receiver.try_recv() {
                Ok(packet) => *pending = Some(packet),
                Err(TryRecvError::Empty) => return 0,
                Err(TryRecvError::Disconnected) => return -1,
            }
        }

        let Some(packet) = pending.as_ref() else {
            return 0;
        };
        *output_length = packet.len();
        if capacity < packet.len() {
            return -2;
        }
        ptr::copy_nonoverlapping(packet.as_ptr(), buffer, packet.len());
        *pending = None;
        1
    }))
    .unwrap_or(-1)
}

/// Copy the latest engine error to a caller-owned UTF-8 buffer.
/// Returns 0 when there is no error, 1 when copied, -2 when capacity is small.
#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_copy_error(
    handle: *mut EtuzaIosEngineHandle,
    buffer: *mut c_char,
    capacity: usize,
    output_length: *mut usize,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        let handle = match handle_ref(handle) {
            Ok(value) => value,
            Err(error) => return error,
        };
        if buffer.is_null() || output_length.is_null() {
            return -1;
        }
        let current = match handle.error.lock() {
            Ok(value) => value,
            Err(_) => return -1,
        };
        let Some(error) = current.as_ref() else {
            *output_length = 0;
            return 0;
        };
        let bytes = error.as_bytes_with_nul();
        *output_length = bytes.len() - 1;
        if capacity < bytes.len() {
            return -2;
        }
        ptr::copy_nonoverlapping(bytes.as_ptr(), buffer.cast::<u8>(), bytes.len());
        1
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_read_stats(
    handle: *mut EtuzaIosEngineHandle,
    output: *mut EtuzaIosEngineStats,
) -> c_int {
    catch_unwind(AssertUnwindSafe(|| {
        let handle = match handle_ref(handle) {
            Ok(value) => value,
            Err(error) => return error,
        };
        if output.is_null() {
            return -1;
        }
        let stats = handle.stats.snapshot();
        ptr::write(
            output,
            EtuzaIosEngineStats {
                uploaded_bytes: stats.uploaded_bytes,
                downloaded_bytes: stats.downloaded_bytes,
                tcp_connections: stats.tcp_connections,
                tcp_failures: stats.tcp_failures,
                dns_queries: stats.dns_queries,
                dns_failures: stats.dns_failures,
                unsupported_udp_packets: stats.unsupported_udp_packets,
            },
        );
        0
    }))
    .unwrap_or(-1)
}

/// Stop and free the engine handle. Do not reuse the pointer afterwards.
#[no_mangle]
pub unsafe extern "C" fn etuza_ios_engine_stop(handle: *mut EtuzaIosEngineHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        let handle = Box::from_raw(handle);
        let shutdown_sender = match handle.shutdown.lock() {
            Ok(mut shutdown) => shutdown.take(),
            Err(_) => None,
        };
        if let Some(sender) = shutdown_sender {
            let _ = sender.send(());
        }

        let worker_thread = match handle.worker.lock() {
            Ok(mut worker) => worker.take(),
            Err(_) => None,
        };
        if let Some(worker) = worker_thread {
            let _ = worker.join();
        }
    }));
}

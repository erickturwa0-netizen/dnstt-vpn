#!/usr/bin/env python3
"""Turn upstream Slipstream Rust client into an Android JNI cdylib."""
import argparse
from pathlib import Path

LIB_RS = r'''mod dns;
mod error;
mod pacing;
mod pinning;
mod runtime;
mod streams;

use jni::objects::{JClass, JString};
use jni::sys::{jboolean, jint, jlong, jstring, JNI_FALSE, JNI_TRUE};
use jni::JNIEnv;
use serde::Deserialize;
use slipstream_core::{parse_host_port, AddressKind};
use slipstream_ffi::{ClientConfig, ResolverMode, ResolverSpec};
use std::collections::HashSet;
use std::sync::{atomic::{AtomicBool, AtomicUsize, Ordering}, Arc, Mutex};
use std::thread::{self, JoinHandle};
use tokio::runtime::Builder;
use tokio::sync::oneshot;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AndroidConfig {
    listen_host: String,
    listen_port: u16,
    domain: String,
    resolver: String,
    authoritative: bool,
    resolver_candidates: Vec<String>,
    keep_alive_interval: usize,
    congestion_control: String,
    gso: bool,
}

struct EngineHandle {
    running: Arc<AtomicBool>,
    last_error: Arc<Mutex<String>>,
    keep_alive_interval: Arc<AtomicUsize>,
    stop_tx: Mutex<Option<oneshot::Sender<()>>>,
    join: Mutex<Option<JoinHandle<()>>>,
}

fn make_handle(config: AndroidConfig) -> Result<*mut EngineHandle, String> {
    if config.listen_port == 0 || config.domain.trim().is_empty() || config.resolver.trim().is_empty() {
        return Err("Slipstream listener port, domain and resolver are required.".to_string());
    }
    let (stop_tx, stop_rx) = oneshot::channel::<()>();
    let running = Arc::new(AtomicBool::new(false));
    let last_error = Arc::new(Mutex::new(String::new()));
    let keep_alive_interval = Arc::new(AtomicUsize::new(config.keep_alive_interval));
    let running_thread = Arc::clone(&running);
    let error_thread = Arc::clone(&last_error);
    let live_keep_alive = Arc::clone(&keep_alive_interval);

    let join = thread::Builder::new().name("etuza-slipstream".to_string()).spawn(move || {
        let runtime = match Builder::new_current_thread().enable_io().enable_time().build() {
            Ok(value) => value,
            Err(error) => {
                if let Ok(mut slot) = error_thread.lock() { *slot = error.to_string(); }
                return;
            }
        };
        let mut ordered = Vec::new();
        let mut seen = HashSet::new();
        let mut all = Vec::with_capacity(1 + config.resolver_candidates.len());
        all.push((config.resolver.clone(), config.authoritative));
        for resolver in &config.resolver_candidates { all.push((resolver.clone(), false)); }
        for (raw, authoritative) in all {
            if !seen.insert(raw.clone()) { continue; }
            match parse_host_port(&raw, 53, AddressKind::Resolver) {
                Ok(resolver) => ordered.push(ResolverSpec {
                    resolver,
                    mode: if authoritative { ResolverMode::Authoritative } else { ResolverMode::Recursive },
                }),
                Err(error) => {
                    if let Ok(mut slot) = error_thread.lock() {
                        *slot = format!("Invalid DNS resolver {raw}: {error}");
                    }
                    return;
                }
            }
        }
        if ordered.is_empty() {
            if let Ok(mut slot) = error_thread.lock() { *slot = "No valid DNS resolver was provided.".to_string(); }
            return;
        }
        let congestion = match config.congestion_control.trim().to_ascii_lowercase().as_str() {
            "" | "auto" => None,
            "bbr" | "dcubic" => Some(config.congestion_control.trim().to_ascii_lowercase()),
            _ => {
                if let Ok(mut slot) = error_thread.lock() { *slot = "Invalid Slipstream congestion control.".to_string(); }
                return;
            }
        };
        let client = ClientConfig {
            tcp_listen_host: &config.listen_host,
            tcp_listen_port: config.listen_port,
            resolvers: &ordered,
            domain: config.domain.trim().trim_end_matches('.'),
            cert: None,
            congestion_control: congestion.as_deref(),
            gso: config.gso,
            keep_alive_interval: config.keep_alive_interval,
            debug_poll: false,
            debug_streams: false,
        };
        running_thread.store(true, Ordering::SeqCst);
        let mut stop_rx = stop_rx;
        let result = runtime.block_on(async {
            tokio::select! {
                _ = &mut stop_rx => Ok(0),
                result = runtime::run_client_with_keepalive(&client, live_keep_alive) => result,
            }
        });
        if let Err(error) = result {
            if let Ok(mut slot) = error_thread.lock() { *slot = error.to_string(); }
        }
        running_thread.store(false, Ordering::SeqCst);
    }).map_err(|error| format!("Could not start Slipstream worker: {error}"))?;

    Ok(Box::into_raw(Box::new(EngineHandle {
        running,
        last_error,
        keep_alive_interval,
        stop_tx: Mutex::new(Some(stop_tx)),
        join: Mutex::new(Some(join)),
    })))
}

#[no_mangle]
pub extern "system" fn Java_com_etuza_tunnelplus_engine_slipstream_SlipstreamNative_nativeStart(
    mut env: JNIEnv, _class: JClass, config_json: JString
) -> jlong {
    let text: String = match env.get_string(&config_json) { Ok(v) => v.into(), Err(_) => return 0 };
    let config: AndroidConfig = match serde_json::from_str(&text) { Ok(v) => v, Err(_) => return 0 };
    make_handle(config).map(|h| h as jlong).unwrap_or(0)
}

#[no_mangle]
pub extern "system" fn Java_com_etuza_tunnelplus_engine_slipstream_SlipstreamNative_nativeStop(
    _env: JNIEnv, _class: JClass, handle: jlong
) {
    if handle == 0 { return; }
    unsafe {
        let boxed = Box::from_raw(handle as *mut EngineHandle);
        if let Ok(mut tx) = boxed.stop_tx.lock() { if let Some(tx) = tx.take() { let _ = tx.send(()); } }
        if let Ok(mut join) = boxed.join.lock() { if let Some(join) = join.take() { let _ = join.join(); } };
    }
}

#[no_mangle]
pub extern "system" fn Java_com_etuza_tunnelplus_engine_slipstream_SlipstreamNative_nativeIsRunning(
    _env: JNIEnv, _class: JClass, handle: jlong
) -> jboolean {
    if handle == 0 { return JNI_FALSE; }
    let h = unsafe { &*(handle as *const EngineHandle) };
    if h.running.load(Ordering::SeqCst) { JNI_TRUE } else { JNI_FALSE }
}

#[no_mangle]
pub extern "system" fn Java_com_etuza_tunnelplus_engine_slipstream_SlipstreamNative_nativeLastError(
    mut env: JNIEnv, _class: JClass, handle: jlong
) -> jstring {
    if handle == 0 { return std::ptr::null_mut(); }
    let h = unsafe { &*(handle as *const EngineHandle) };
    let message = h.last_error.lock().map(|s| s.clone()).unwrap_or_else(|_| "Slipstream state unavailable.".to_string());
    env.new_string(message).map(|s| s.into_raw()).unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "system" fn Java_com_etuza_tunnelplus_engine_slipstream_SlipstreamNative_nativeUpdateKeepAliveInterval(
    _env: JNIEnv, _class: JClass, handle: jlong, interval_ms: jint
) -> jboolean {
    if handle == 0 || !(1..=65535).contains(&interval_ms) { return JNI_FALSE; }
    let h = unsafe { &*(handle as *const EngineHandle) };
    h.keep_alive_interval.store(interval_ms as usize, Ordering::SeqCst);
    JNI_TRUE
}
'''

def replace_once(path: Path, old: str, new: str, label: str) -> None:
    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"{label}: expected exactly one upstream match, found {count}")
    path.write_text(text.replace(old, new, 1), encoding="utf-8")

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("source")
    args = parser.parse_args()
    root = Path(args.source).resolve()
    manifest = root / "crates/slipstream-client/Cargo.toml"
    source = root / "crates/slipstream-client/src/lib.rs"
    runtime = root / "crates/slipstream-client/src/runtime.rs"
    cargo = manifest.read_text(encoding="utf-8")

    if "[lib]" not in cargo:
        lib = '[lib]\nname = "etuza_slipstream"\npath = "src/lib.rs"\ncrate-type = ["cdylib"]\n\n'
        cargo = cargo.replace("[dependencies]", lib + "[dependencies]", 1)
    for dep in ('jni = "0.21"', 'serde = { workspace = true }', 'serde_json = { workspace = true }'):
        key = dep.split("=", 1)[0].strip()
        if not any(line.strip().startswith(key + " ") or line.strip().startswith(key + "=") for line in cargo.splitlines()):
            cargo = cargo.replace("[dependencies]", "[dependencies]\n" + dep, 1)
    manifest.write_text(cargo, encoding="utf-8")

    replace_once(runtime, "use std::sync::Arc;",
        "use std::sync::atomic::{AtomicUsize, Ordering};\nuse std::sync::Arc;",
        "Import live keep-alive atomic")
    replace_once(runtime,
        "pub async fn run_client(config: &ClientConfig<'_>) -> Result<i32, ClientError> {",
        """pub async fn run_client(config: &ClientConfig<'_>) -> Result<i32, ClientError> {
    run_client_with_keepalive(config, Arc::new(AtomicUsize::new(config.keep_alive_interval))).await
}

pub async fn run_client_with_keepalive(
    config: &ClientConfig<'_>,
    live_keep_alive: Arc<AtomicUsize>,
) -> Result<i32, ClientError> {""",
        "Expose JNI-callable runtime control")
    replace_once(runtime,
        """        unsafe {
            picoquic_set_callback(cnx, Some(client_callback), state_ptr as *mut _);
            picoquic_enable_path_callbacks(cnx, 1);
            if config.keep_alive_interval > 0 {
                picoquic_enable_keep_alive(cnx, config.keep_alive_interval as u64 * 1000);
            } else {
                picoquic_disable_keep_alive(cnx);
            }
        }""",
        """        let initial_keep_alive_interval = live_keep_alive.load(Ordering::SeqCst);
        unsafe {
            picoquic_set_callback(cnx, Some(client_callback), state_ptr as *mut _);
            picoquic_enable_path_callbacks(cnx, 1);
            if initial_keep_alive_interval > 0 {
                picoquic_enable_keep_alive(cnx, initial_keep_alive_interval as u64 * 1000);
            } else {
                picoquic_disable_keep_alive(cnx);
            }
        }""",
        "Read dynamic interval outside unsafe block")
    replace_once(runtime,
        """        let mut last_flow_block_log_at = 0u64;

        loop {
            let current_time = unsafe { picoquic_current_time() };""",
        """        let mut last_flow_block_log_at = 0u64;
        let mut applied_keep_alive_interval = initial_keep_alive_interval;

        loop {
            let requested_keep_alive_interval = live_keep_alive.load(Ordering::SeqCst);
            if requested_keep_alive_interval != applied_keep_alive_interval {
                unsafe {
                    if requested_keep_alive_interval > 0 {
                        picoquic_enable_keep_alive(cnx, requested_keep_alive_interval as u64 * 1000);
                    } else {
                        picoquic_disable_keep_alive(cnx);
                    }
                }
                applied_keep_alive_interval = requested_keep_alive_interval;
            }
            let current_time = unsafe { picoquic_current_time() };""",
        "Apply keep-alive changes to active QUIC connection")

    source.write_text(LIB_RS, encoding="utf-8")
    print("Prepared Slipstream JNI shared library with live keep-alive updates.")

if __name__ == "__main__":
    main()

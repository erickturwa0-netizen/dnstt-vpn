use jni::objects::{JObject, JString};
use jni::sys::{jint, jlongArray};
use jni::JNIEnv;
use std::os::fd::{FromRawFd, OwnedFd};
use std::panic::AssertUnwindSafe;
use std::sync::OnceLock;

use etuza_tunnel_core::{TunnelConfig, TunnelProtocol};

mod tun2socks;

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();

fn runtime() -> Result<&'static tokio::runtime::Runtime, String> {
    if let Some(runtime) = RUNTIME.get() {
        return Ok(runtime);
    }
    let built = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|error| format!("Tokio runtime creation failed: {error}"))?;
    let _ = RUNTIME.set(built);
    RUNTIME.get().ok_or_else(|| "Tokio runtime unavailable".to_string())
}

fn read_jstring(env: &mut JNIEnv, value: JString) -> Result<String, String> {
    env.get_string(&value)
        .map(|value| value.into())
        .map_err(|error| format!("JNI string conversion failed: {error}"))
}

#[no_mangle]
pub extern "system" fn Java_com_dnstt_vpn_RustTunEngine_nativeStart(
    mut env: JNIEnv,
    _this: JObject,
    tun_fd: jint,
    mtu: jint,
    proxy_host: JString,
    proxy_port: jint,
    dns_over_https: jint,
    slipstream_ssh: jint,
) -> jint {
    android_logger::init_once(
        android_logger::Config::default().with_tag("ETUZA-RUST-TUN"),
    );

    let result = std::panic::catch_unwind(AssertUnwindSafe(|| {
        if tun_fd < 0 {
            return Err("Invalid TUN file descriptor".to_string());
        }
        // Take ownership immediately so every later early-return closes the duplicated fd.
        let owned_fd = unsafe { OwnedFd::from_raw_fd(tun_fd) };
        let host = read_jstring(&mut env, proxy_host)?;
        if proxy_port <= 0 || proxy_port > 65535 {
            return Err("Invalid local SOCKS5 endpoint".to_string());
        }
        if dns_over_https != 0 && dns_over_https != 1 {
            return Err("Invalid DNS forwarding mode".to_string());
        }
        if slipstream_ssh != 0 && slipstream_ssh != 1 {
            return Err("Invalid Slipstream SSH mode".to_string());
        }

        let config = TunnelConfig {
            protocol: if slipstream_ssh == 1 {
                TunnelProtocol::SlipstreamSsh
            } else {
                TunnelProtocol::DnsttSsh
            },
            local_socks5_host: host.clone(),
            local_socks5_port: proxy_port as u16,
            mtu: u16::try_from(mtu).map_err(|_| "Invalid TUN MTU".to_string())?,
            dns_over_https: dns_over_https == 1,
        };
        config.validate().map_err(|error| error.to_string())?;

        let rt = runtime()?;
        tun2socks::start(
            rt,
            owned_fd,
            usize::from(config.mtu),
            config.local_socks5_host,
            config.local_socks5_port,
            config.dns_over_https,
            config.protocol == TunnelProtocol::SlipstreamSsh,
        )
    }));

    match result {
        Ok(Ok(())) => 0,
        Ok(Err(error)) => {
            log::error!("nativeStart failed: {error}");
            -1
        }
        Err(_) => {
            log::error!("nativeStart panicked");
            -2
        }
    }
}

#[no_mangle]
pub extern "system" fn Java_com_dnstt_vpn_RustTunEngine_nativeStop(
    _env: JNIEnv,
    _this: JObject,
) {
    let _ = std::panic::catch_unwind(|| tun2socks::stop());
}

#[no_mangle]
pub extern "system" fn Java_com_dnstt_vpn_RustTunEngine_nativeStats(
    mut env: JNIEnv,
    _this: JObject,
) -> jlongArray {
    let (uploaded, downloaded) = tun2socks::stats();
    match env.new_long_array(2) {
        Ok(array) => {
            let values = [uploaded as i64, downloaded as i64];
            if env.set_long_array_region(&array, 0, &values).is_err() {
                return std::ptr::null_mut();
            }
            array.into_raw()
        }
        Err(_) => std::ptr::null_mut(),
    }
}

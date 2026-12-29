#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::fs;
use std::sync::{atomic::{AtomicBool, Ordering}, Arc, Mutex};
use tauri::{Manager, State};
use etuza_tunnel_core::{profile::EtuzaProfileFile, TunnelConfig, TunnelProtocol};
use etuza_route_manager::{RouteConfig, RouteLease};
use etuza_server_sync::StoredServerProfile;
use etuza_tunnel_transport::{DesktopTunnelConfig, DesktopTunnelProfile, DesktopTunnelSession};

fn to_desktop_tunnel_profile(profile: &StoredServerProfile) -> DesktopTunnelProfile {
    DesktopTunnelProfile {
        tunnel_type: profile.tunnel_type.clone(),
        domain: profile.domain.clone(),
        public_key: profile.public_key.clone(),
        ssh_host_fingerprint: profile.ssh_host_fingerprint.clone(),
        dns_resolver: profile.dns_resolver.clone(),
        ssh_username: profile.ssh_username.clone(),
        ssh_password: profile.ssh_password.clone(),
        slipstream_connection_method: profile.slipstream_connection_method.clone(),
        authoritative_mode: profile.authoritative_mode,
        slipstream_keep_alive_interval_ms: profile.slipstream_keep_alive_interval,
        slipstream_congestion_control: profile.slipstream_congestion_control.clone(),
    }
}


#[cfg(target_os = "macos")]
mod macos_tun;
#[cfg(target_os = "macos")]
use macos_tun::{MacOsTunDevice, MacOsTunStatus};

#[cfg(target_os = "macos")]
#[derive(Default)]
struct MacOsTunState(Mutex<Option<Arc<MacOsTunDevice>>>);

struct MacOsActiveTunnel {
    session: DesktopTunnelSession<MacOsTunDevice>,
    routes: RouteLease,
}

#[derive(Default)]
struct MacOsSessionState {
    active: Mutex<Option<MacOsActiveTunnel>>,
    starting: AtomicBool,
}

#[tauri::command]
fn validate_tunnel_config(
    protocol: String,
    proxy_host: String,
    proxy_port: u16,
    mtu: u16,
    dns_over_https: bool,
) -> Result<String, String> {
    let config = TunnelConfig {
        protocol: TunnelProtocol::parse(&protocol).map_err(|error| error.to_string())?,
        local_socks5_host: proxy_host,
        local_socks5_port: proxy_port,
        mtu,
        dns_over_https,
    };
    config.validate().map_err(|error| error.to_string())?;
    Ok(format!("{} configuration is valid", config.protocol.as_str()))
}

/// Import and store a clean .etuza profile. Secrets are removed by the
/// shared codec before the profile is written into the app data directory.
#[tauri::command]
fn import_etuza_profile(app: tauri::AppHandle, json: String) -> Result<String, String> {
    let profile = EtuzaProfileFile::parse_json(&json)?;
    let clean_json = profile.to_json()?;
    let mut safe_name: String = profile
        .profile
        .name
        .chars()
        .filter(|character| character.is_ascii_alphanumeric() || *character == '-' || *character == '_')
        .collect();
    if safe_name.is_empty() {
        safe_name = "etuza-profile".to_owned();
    }

    let profile_directory = app
        .path()
        .app_data_dir()
        .map_err(|error| format!("Could not resolve ETUZA app data folder: {error}"))?
        .join("profiles");
    fs::create_dir_all(&profile_directory)
        .map_err(|error| format!("Could not create profile folder: {error}"))?;
    fs::write(profile_directory.join(format!("{safe_name}.etuza")), &clean_json)
        .map_err(|error| format!("Could not save ETUZA profile: {error}"))?;

    Ok(clean_json)
}

/// Pull enabled VPN profiles from the ETUZA website. Public metadata is
/// returned to the WebView; complete credentials stay in the OS credential vault.
#[tauri::command]
async fn update_servers() -> Result<Vec<etuza_server_sync::ServerProfileSummary>, String> {
    let refresh_entry = keyring::Entry::new("ETUZA Tunnel Plus", "server-sync-refresh-token")
        .map_err(|error| format!("Could not open the OS credential store: {error}"))?;
    let refresh_token = match refresh_entry.get_password() {
        Ok(value) => Some(value),
        Err(keyring::Error::NoEntry) => None,
        Err(error) => return Err(format!("Could not read the ETUZA session: {error}")),
    };

    let result = etuza_server_sync::fetch_enabled_profiles(refresh_token.as_deref()).await?;

    // Save every complete profile under its stable website ID before exposing
    // the new list. The native VPN engine can read these entries later without
    // sending secrets through the WebView.
    let mut current_ids = Vec::with_capacity(result.secure_profiles.len());
    for profile in &result.secure_profiles {
        let account = format!("server-profile:{}", profile.id);
        let entry = keyring::Entry::new("ETUZA Tunnel Plus", &account)
            .map_err(|error| format!("Could not open secure storage for {}: {error}", profile.name))?;
        let payload = serde_json::to_string(profile)
            .map_err(|error| format!("Could not encode secure profile {}: {error}", profile.name))?;
        entry.set_password(&payload)
            .map_err(|error| format!("Could not save secure profile {}: {error}", profile.name))?;
        current_ids.push(profile.id.clone());
    }

    // Profiles disabled or removed on the website must no longer remain usable
    // from the desktop credential vault.
    let index_entry = keyring::Entry::new("ETUZA Tunnel Plus", "server-profile-ids")
        .map_err(|error| format!("Could not open the server profile index: {error}"))?;
    let previous_ids: Vec<String> = match index_entry.get_password() {
        Ok(value) => serde_json::from_str(&value)
            .map_err(|error| format!("The saved server profile index is invalid: {error}"))?,
        Err(keyring::Error::NoEntry) => Vec::new(),
        Err(error) => return Err(format!("Could not read the saved server profile index: {error}")),
    };

    for old_id in previous_ids.iter().filter(|id| !current_ids.contains(id)) {
        let account = format!("server-profile:{old_id}");
        let entry = keyring::Entry::new("ETUZA Tunnel Plus", &account)
            .map_err(|error| format!("Could not open removed profile credential: {error}"))?;
        match entry.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => {}
            Err(error) => return Err(format!("Could not remove disabled server credentials: {error}")),
        }
    }

    let index_json = serde_json::to_string(&current_ids)
        .map_err(|error| format!("Could not encode the server profile index: {error}"))?;
    index_entry.set_password(&index_json)
        .map_err(|error| format!("Could not save the server profile index: {error}"))?;

    refresh_entry.set_password(&result.refresh_token)
        .map_err(|error| format!("Could not save the ETUZA app session: {error}"))?;

    Ok(result.profiles)
}

/// Open an ephemeral macOS utun packet interface. This does not configure
/// addresses, DNS, gateways or routes and does not redirect internet traffic.
#[cfg(target_os = "macos")]
#[tauri::command]
fn prepare_macos_tun(
    state: State<'_, MacOsTunState>,
    mtu: u16,
) -> Result<MacOsTunStatus, String> {
    let mut guard = state
        .0
        .lock()
        .map_err(|_| "macOS TUN state is unavailable.".to_owned())?;

    if let Some(device) = guard.as_ref() {
        return Ok(device.status());
    }

    let device = Arc::new(MacOsTunDevice::open(mtu)?);
    let status = device.status();
    *guard = Some(device);
    Ok(status)
}

#[cfg(target_os = "macos")]
#[tauri::command]
fn stop_macos_tun(state: State<'_, MacOsTunState>) -> Result<String, String> {
    let mut guard = state
        .0
        .lock()
        .map_err(|_| "macOS TUN state is unavailable.".to_owned())?;
    if let Some(device) = guard.take() {
        etuza_tunnel_core::device::PacketDevice::shutdown(&*device)?;
        drop(device);
        Ok("macOS utun packet interface stopped.".to_owned())
    } else {
        Ok("macOS utun packet interface was not running.".to_owned())
    }
}

#[cfg(target_os = "macos")]
#[tauri::command]
fn macos_tun_status(state: State<'_, MacOsTunState>) -> Result<Option<MacOsTunStatus>, String> {
    let guard = state
        .0
        .lock()
        .map_err(|_| "macOS TUN state is unavailable.".to_owned())?;
    Ok(guard.as_ref().map(MacOsTunDevice::status))
}


/// Starts DNSTT/SSH or Slipstream/SSH through the secure website profile,
/// then installs macOS split routes and DNS policy transactionally.
#[cfg(target_os = "macos")]
#[tauri::command]
async fn connect_macos_tunnel(
    app: tauri::AppHandle,
    tun_state: State<'_, MacOsTunState>,
    tunnel_state: State<'_, MacOsSessionState>,
    profile_id: String,
) -> Result<String, String> {
    if tunnel_state.starting.compare_exchange(false, true, Ordering::AcqRel, Ordering::Relaxed).is_err() {
        return Err("An ETUZA connection is already starting.".to_owned());
    }
    struct StartingGuard<'a>(&'a AtomicBool);
    impl Drop for StartingGuard<'_> {
        fn drop(&mut self) { self.0.store(false, Ordering::Release); }
    }
    let _starting = StartingGuard(&tunnel_state.starting);

    if tunnel_state.active.lock().map_err(|_| "macOS tunnel state is unavailable.")?.is_some() {
        return Err("ETUZA is already connected.".to_owned());
    }
    if profile_id.trim().is_empty() {
        return Err("Select a server profile before connecting.".to_owned());
    }

    let entry = keyring::Entry::new("ETUZA Tunnel Plus", &format!("server-profile:{profile_id}"))
        .map_err(|error| format!("Could not open secure server profile: {error}"))?;
    let json = entry.get_password()
        .map_err(|error| format!("Could not read the secure server profile: {error}"))?;
    let profile: StoredServerProfile = serde_json::from_str(&json)
        .map_err(|error| format!("The saved server profile is invalid: {error}"))?;

    let device = {
        let mut guard = tun_state.0.lock().map_err(|_| "macOS TUN state is unavailable.")?;
        if let Some(device) = guard.as_ref() {
            device.clone()
        } else {
            let device = Arc::new(MacOsTunDevice::open(1400)?);
            *guard = Some(device.clone());
            device
        }
    };

    let resource_dir = app.path().resource_dir()
        .map_err(|error| format!("Could not resolve ETUZA resource directory: {error}"))?;
    let (config, protocol) = DesktopTunnelConfig::from_profile(&to_desktop_tunnel_profile(&profile), &resource_dir)?;
    let session = DesktopTunnelSession::start(config, device.clone(), protocol).await?;

    let status = device.status();
    let dns_resolver = profile.dns_resolver.as_deref().unwrap_or("8.8.8.8:53");
    let routes = match RouteLease::install(RouteConfig {
        interface_name: status.interface_name,
        dns_resolver: dns_resolver.to_owned(),
    }) {
        Ok(routes) => routes,
        Err(error) => {
            let _ = session.stop().await;
            return Err(format!("Transport started, but macOS routes/DNS were not installed; the tunnel was stopped: {error}"));
        }
    };

    *tunnel_state.active.lock().map_err(|_| "macOS tunnel state is unavailable.")? =
        Some(MacOsActiveTunnel { session, routes });
    Ok(format!("ETUZA connected through {}. TCP and DNS are routed through the verified SSH/SOCKS5 tunnel; other UDP is not supported.", profile.name))
}

#[cfg(target_os = "macos")]
#[tauri::command]
async fn disconnect_macos_tunnel(
    tun_state: State<'_, MacOsTunState>,
    tunnel_state: State<'_, MacOsSessionState>,
) -> Result<String, String> { 
    let mut cleanup_errors = Vec::new();
    let active = tunnel_state.active.lock()
        .map_err(|_| "macos tunnel state is unavailable.")?
        .take();

    if let Some(active) = active {
        // Keep the host DNS/underlay bypass in place until packet forwarding,
        // SSH and the outer DNS tunnel have stopped.
        if let Err(error) = active.session.stop().await {
            cleanup_errors.push(format!("Transport stop: {error}"));
        }
        if let Err(error) = active.routes.stop() {
            cleanup_errors.push(format!("Route/DNS restore: {error}"));
        }
    }

    // Always close the virtual adapter, even when an earlier cleanup step
    // reported an error. This avoids leaving an orphaned TUN session.
    let mut tun = tun_state.0.lock()
        .map_err(|_| "macos TUN state is unavailable.")?;
    if let Some(device) = tun.take() {
        if let Err(error) = etuza_tunnel_core::device::PacketDevice::shutdown(&*device) {
            cleanup_errors.push(format!("TUN shutdown: {error}"));
        }
    }

    if cleanup_errors.is_empty() {
        Ok("ETUZA tunnel disconnected; transport stopped and route/DNS cleanup completed.".to_owned())
    } else {
        Err(format!("ETUZA disconnected with cleanup warnings: {}", cleanup_errors.join("; ")))
    }
}

#[tauri::command]
fn macos_tunnel_stats(
    tunnel_state: State<'_, MacOsSessionState>,
) -> Result<Option<etuza_tunnel_core::packet_engine::PacketEngineStatsSnapshot>, String> {
    let guard = tunnel_state.active.lock().map_err(|_| "macOS tunnel state is unavailable.")?;
    Ok(guard.as_ref().map(|active| active.session.stats()))
}

fn main() {
    let builder = tauri::Builder::default();

    #[cfg(target_os = "macos")]
    let builder = builder.manage(MacOsTunState::default()).manage(MacOsSessionState::default());

    #[cfg(target_os = "macos")]
    let builder = builder.invoke_handler(tauri::generate_handler![
        validate_tunnel_config,
        import_etuza_profile,
        update_servers,
        prepare_macos_tun,
        stop_macos_tun,
        macos_tun_status,
        connect_macos_tunnel,
        disconnect_macos_tunnel,
        macos_tunnel_stats
    ]);

    #[cfg(not(target_os = "macos"))]
    let builder = builder.invoke_handler(tauri::generate_handler![
        validate_tunnel_config,
        import_etuza_profile,
        update_servers
    ]);

    builder
        .run(tauri::generate_context!())
        .expect("error while running ETUZA Tunnel Plus");
}

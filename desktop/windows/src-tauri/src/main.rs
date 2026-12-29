#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::fs;
use std::sync::Mutex;
use tauri::{Manager, State};
use etuza_tunnel_core::{profile::EtuzaProfileFile, TunnelConfig, TunnelProtocol};

#[cfg(windows)]
mod windows_tun;
#[cfg(windows)]
use windows_tun::{WindowsTunDevice, WindowsTunStatus};

#[cfg(windows)]
#[derive(Default)]
struct WindowsTunState(Mutex<Option<WindowsTunDevice>>);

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

/// Import and store a clean .etuza profile. The shared codec removes secrets
/// before the file is written into this user's application data directory.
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

/// Pull enabled VPN profiles from the ETUZA website. Only public profile
/// metadata is passed to the WebView; SSH/SOCKS5 secrets are never persisted.
#[tauri::command]
async fn update_servers(
    app: tauri::AppHandle,
) -> Result<Vec<etuza_server_sync::ServerProfileSummary>, String> {
    let app_data_dir = app
        .path()
        .app_data_dir()
        .map_err(|error| format!("Could not resolve ETUZA app data folder: {error}"))?;
    fs::create_dir_all(&app_data_dir)
        .map_err(|error| format!("Could not create ETUZA app data folder: {error}"))?;

    // This is a low-privilege anonymous Supabase session, not an admin login.
    // It can only read enabled VPN profiles through the website API.
    let session_path = app_data_dir.join("server-sync-refresh-token");
    let refresh_token = fs::read_to_string(&session_path)
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty());

    let result = etuza_server_sync::fetch_enabled_profiles(refresh_token.as_deref()).await?;

    // Retain the anonymous refresh token so repeated updates reuse one device
    // session instead of creating a new anonymous Supabase user each time.
    let _ = fs::write(&session_path, result.refresh_token.as_bytes());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&session_path, fs::Permissions::from_mode(0o600));
    }

    Ok(result.profiles)
}

/// Prepare the signed Wintun virtual interface for the future packet engine.
/// It intentionally leaves IP addresses, DNS, gateways and routes untouched.
#[cfg(windows)]
#[tauri::command]
fn prepare_windows_tun(
    app: tauri::AppHandle,
    state: State<'_, WindowsTunState>,
    mtu: u16,
) -> Result<WindowsTunStatus, String> {
    let mut guard = state
        .0
        .lock()
        .map_err(|_| "Windows TUN state is unavailable.".to_owned())?;

    if let Some(device) = guard.as_ref() {
        return Ok(device.status());
    }

    let dll_path = app
        .path()
        .resource_dir()
        .map_err(|error| format!("Could not resolve ETUZA resources folder: {error}"))?
        .join("wintun.dll");

    let device = WindowsTunDevice::open_or_create(&dll_path, mtu)?;
    let status = device.status();
    *guard = Some(device);
    Ok(status)
}

#[cfg(windows)]
#[tauri::command]
fn stop_windows_tun(state: State<'_, WindowsTunState>) -> Result<String, String> {
    let mut guard = state
        .0
        .lock()
        .map_err(|_| "Windows TUN state is unavailable.".to_owned())?;
    if let Some(device) = guard.take() {
        device.shutdown()?;
        drop(device);
        Ok("Wintun packet session stopped.".to_owned())
    } else {
        Ok("Wintun packet session was not running.".to_owned())
    }
}

#[cfg(windows)]
#[tauri::command]
fn windows_tun_status(
    state: State<'_, WindowsTunState>,
) -> Result<Option<WindowsTunStatus>, String> {
    let guard = state
        .0
        .lock()
        .map_err(|_| "Windows TUN state is unavailable.".to_owned())?;
    Ok(guard.as_ref().map(WindowsTunDevice::status))
}

fn main() {
    let builder = tauri::Builder::default();

    #[cfg(windows)]
    let builder = builder.manage(WindowsTunState::default());

    #[cfg(windows)]
    let builder = builder.invoke_handler(tauri::generate_handler![
        validate_tunnel_config,
        import_etuza_profile,
        prepare_windows_tun,
        stop_windows_tun,
        windows_tun_status
    ]);

    #[cfg(not(windows))]
    let builder = builder.invoke_handler(tauri::generate_handler![
        validate_tunnel_config,
        import_etuza_profile,
        update_servers
    ]);

    builder
        .run(tauri::generate_context!())
        .expect("error while running ETUZA Tunnel Plus");
}

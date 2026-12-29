use std::fs;
use std::sync::Mutex;
use tauri::{Manager, State};
use etuza_tunnel_core::{profile::EtuzaProfileFile, TunnelConfig, TunnelProtocol};

#[derive(Default)]
struct LinuxTunState(Mutex<Option<etuza_tunnel_core::linux_tun::LinuxTunDevice>>);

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

#[tauri::command]
fn import_etuza_profile(app: tauri::AppHandle, json: String) -> Result<String, String> {
    let profile = EtuzaProfileFile::parse_json(&json)?;
    let clean_json = profile.to_json()?;
    let safe_name: String = profile
        .profile
        .name
        .chars()
        .filter(|character| character.is_ascii_alphanumeric() || *character == '-' || *character == '_')
        .collect();
    let safe_name = if safe_name.is_empty() { "etuza-profile" } else { &safe_name };

    let directory = app
        .path()
        .app_data_dir()
        .map_err(|error| format!("Could not resolve ETUZA app data folder: {error}"))?
        .join("profiles");
    fs::create_dir_all(&directory)
        .map_err(|error| format!("Could not create ETUZA profile folder: {error}"))?;
    fs::write(directory.join(format!("{safe_name}.etuza")), &clean_json)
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

/// Create the L3 TUN interface only. It does not assign addresses, DNS or routes.
#[tauri::command]
fn prepare_linux_tun(
    state: State<'_, LinuxTunState>,
    mtu: u16,
) -> Result<etuza_tunnel_core::linux_tun::LinuxTunStatus, String> {
    let mut guard = state
        .0
        .lock()
        .map_err(|_| "Linux TUN state is unavailable.".to_owned())?;
    if let Some(device) = guard.as_ref() {
        return Ok(device.status());
    }
    let device = etuza_tunnel_core::linux_tun::LinuxTunDevice::open("etuza0", mtu)?;
    let status = device.status();
    *guard = Some(device);
    Ok(status)
}

#[tauri::command]
fn stop_linux_tun(state: State<'_, LinuxTunState>) -> Result<String, String> {
    let mut guard = state
        .0
        .lock()
        .map_err(|_| "Linux TUN state is unavailable.".to_owned())?;
    if let Some(device) = guard.take() {
        etuza_tunnel_core::device::PacketDevice::shutdown(&device)?;
    }
    Ok("Linux TUN interface stopped.".to_owned())
}

#[tauri::command]
fn linux_tun_status(
    state: State<'_, LinuxTunState>,
) -> Result<Option<etuza_tunnel_core::linux_tun::LinuxTunStatus>, String> {
    let guard = state
        .0
        .lock()
        .map_err(|_| "Linux TUN state is unavailable.".to_owned())?;
    Ok(guard.as_ref().map(|device| device.status()))
}

fn main() {
    tauri::Builder::default()
        .manage(LinuxTunState::default())
        .invoke_handler(tauri::generate_handler![
            validate_tunnel_config,
            import_etuza_profile,
            prepare_linux_tun,
            stop_linux_tun,
            linux_tun_status
        ])
        .run(tauri::generate_context!())
        .expect("error while running ETUZA Tunnel Plus Linux");
}

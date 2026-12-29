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

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use etuza_tunnel_core::{TunnelConfig, TunnelProtocol};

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

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![validate_tunnel_config])
        .run(tauri::generate_context!())
        .expect("error while running ETUZA Tunnel Plus");
}

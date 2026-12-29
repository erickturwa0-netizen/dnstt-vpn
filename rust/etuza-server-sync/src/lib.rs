use reqwest::{Client, StatusCode};
use serde::{Deserialize, Serialize};
use std::time::Duration;

const SUPABASE_URL: &str = "https://vfdiuratrukfsubwldaq.supabase.co";
const SUPABASE_PUBLISHABLE_KEY: &str = "sb_publishable_t_cOZ0Z0Z9QlIRQF-2YaLA_xJvLHxc8";
const WEBSITE_PROFILES_URL: &str =
    "https://etuza-tunnel-plus-web.vercel.app/api/server-profiles";

#[derive(Debug, Deserialize)]
struct AuthSession {
    access_token: String,
    refresh_token: String,
}

#[derive(Debug, Deserialize)]
struct ProfilesEnvelope {
    profiles: Vec<RemoteProfile>,
}

#[derive(Debug, Deserialize)]
struct RemoteProfile {
    #[serde(default)]
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    tunnel_type: String,
    #[serde(default)]
    host: String,
    #[serde(default)]
    port: u16,
    #[serde(default)]
    ssh_port: u16,
    domain: Option<String>,
    dns_resolver: Option<String>,
    #[serde(default)]
    dns_transport: String,
    #[serde(default)]
    enabled: bool,
    #[serde(default)]
    access_code_required: bool,
    public_key: Option<String>,
    ssh_host_fingerprint: Option<String>,
    ssh_username: Option<String>,
    ssh_password: Option<String>,
    slipstream_connection_method: Option<String>,
    slipstream_socks_username: Option<String>,
    slipstream_socks_password: Option<String>,
    #[serde(default)]
    authoritative_mode: bool,
    #[serde(default = "default_true")]
    auto_tune: bool,
    #[serde(default = "default_keep_alive")]
    slipstream_keep_alive_interval: u32,
    #[serde(default = "default_idle_timeout")]
    slipstream_idle_timeout_seconds: u32,
    slipstream_congestion_control: Option<String>,
    #[serde(default)]
    slipstream_gso: bool,
    #[serde(default = "default_grace")]
    access_grace_seconds: u32,
}

fn default_true() -> bool { true }
fn default_keep_alive() -> u32 { 5000 }
fn default_idle_timeout() -> u32 { 1800 }
fn default_grace() -> u32 { 25 }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredServerProfile {
    pub id: String,
    pub name: String,
    pub tunnel_type: String,
    pub host: String,
    pub port: u16,
    pub ssh_port: u16,
    pub domain: Option<String>,
    pub public_key: Option<String>,
    #[serde(default)]
    pub ssh_host_fingerprint: Option<String>,
    pub dns_transport: String,
    pub dns_resolver: Option<String>,
    pub ssh_username: Option<String>,
    pub ssh_password: Option<String>,
    pub slipstream_connection_method: Option<String>,
    pub slipstream_socks_username: Option<String>,
    pub slipstream_socks_password: Option<String>,
    pub authoritative_mode: bool,
    pub auto_tune: bool,
    pub slipstream_keep_alive_interval: u32,
    pub slipstream_idle_timeout_seconds: u32,
    pub slipstream_congestion_control: Option<String>,
    pub slipstream_gso: bool,
    pub access_code_required: bool,
    pub access_grace_seconds: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ServerProfileSummary {
    pub id: String,
    pub name: String,
    pub tunnel_type: String,
    pub host: String,
    pub port: u16,
    pub ssh_port: u16,
    pub domain: Option<String>,
    pub dns_resolver: Option<String>,
    pub access_code_required: bool,
}

pub struct ServerSyncResult {
    pub profiles: Vec<ServerProfileSummary>,
    /// Full profile payload, including credentials, for native secure storage.
    /// Never serialize this field to the desktop WebView.
    pub secure_profiles: Vec<StoredServerProfile>,
    pub refresh_token: String,
}

fn auth_error(status: StatusCode, body: &str) -> String {
    let details = serde_json::from_str::<serde_json::Value>(body)
        .ok()
        .and_then(|value| {
            value
                .get("msg")
                .or_else(|| value.get("message"))
                .or_else(|| value.get("error_description"))
                .or_else(|| value.get("error"))
                .and_then(|value| value.as_str())
                .map(str::to_owned)
        })
        .unwrap_or_else(|| body.chars().take(240).collect());

    let normalized = details.to_lowercase();
    if normalized.contains("anonymous")
        || normalized.contains("anonymous_provider_disabled")
        || normalized.contains("anonymous sign")
    {
        return "ETUZA server sync needs Anonymous Sign-ins enabled in Supabase Authentication.".to_owned();
    }

    format!("Supabase authentication failed (HTTP {}): {}", status.as_u16(), details)
}

async fn parse_auth_response(response: reqwest::Response) -> Result<AuthSession, String> {
    let status = response.status();
    let body = response
        .text()
        .await
        .map_err(|error| format!("Could not read Supabase authentication response: {error}"))?;
    if !status.is_success() {
        return Err(auth_error(status, &body));
    }
    let session: AuthSession = serde_json::from_str(&body)
        .map_err(|error| format!("Supabase returned an invalid session: {error}"))?;
    if session.access_token.is_empty() || session.refresh_token.is_empty() {
        return Err("Supabase did not return a complete anonymous session.".to_owned());
    }
    Ok(session)
}

async fn sign_in_anonymously(client: &Client) -> Result<AuthSession, String> {
    let response = client
        .post(format!("{SUPABASE_URL}/auth/v1/signup"))
        .header("apikey", SUPABASE_PUBLISHABLE_KEY)
        .bearer_auth(SUPABASE_PUBLISHABLE_KEY)
        .json(&serde_json::json!({ "data": {} }))
        .send()
        .await
        .map_err(|error| format!("Could not reach Supabase authentication: {error}"))?;
    parse_auth_response(response).await
}

async fn refresh_anonymous_session(
    client: &Client,
    refresh_token: &str,
) -> Result<AuthSession, String> {
    let response = client
        .post(format!("{SUPABASE_URL}/auth/v1/token?grant_type=refresh_token"))
        .header("apikey", SUPABASE_PUBLISHABLE_KEY)
        .bearer_auth(SUPABASE_PUBLISHABLE_KEY)
        .json(&serde_json::json!({ "refresh_token": refresh_token }))
        .send()
        .await
        .map_err(|error| format!("Could not refresh the ETUZA app session: {error}"))?;
    parse_auth_response(response).await
}

async fn fetch_with_access_token(
    client: &Client,
    access_token: &str,
) -> Result<reqwest::Response, String> {
    client
        .get(WEBSITE_PROFILES_URL)
        .bearer_auth(access_token)
        .header("Accept", "application/json")
        .send()
        .await
        .map_err(|error| format!("Could not reach ETUZA website server profiles: {error}"))
}

fn is_supported_tunnel(tunnel_type: &str) -> bool {
    matches!(tunnel_type.trim().to_ascii_lowercase().as_str(), "dnstt_ssh" | "slipstream_ssh")
}

/// Fetches the website's enabled DNSTT + SSH and Slipstream + SSH profiles.
///
/// Only non-secret display/configuration metadata is returned to the desktop UI.
/// SSH and SOCKS5 credentials remain inside the HTTP response handling path and
/// are never written to disk or serialized into the WebView.
pub async fn fetch_enabled_profiles(
    cached_refresh_token: Option<&str>,
) -> Result<ServerSyncResult, String> {
    let client = Client::builder()
        .timeout(Duration::from_secs(20))
        .user_agent("ETUZA-Tunnel-Plus-Desktop/1.0")
        .build()
        .map_err(|error| format!("Could not initialize ETUZA network client: {error}"))?;

    // Reuse the saved anonymous session where possible. If it has expired,
    // start a new anonymous session; this account can only read enabled VPN profiles.
    let mut session = match cached_refresh_token.filter(|token| !token.trim().is_empty()) {
        Some(token) => match refresh_anonymous_session(&client, token).await {
            Ok(session) => session,
            Err(_) => sign_in_anonymously(&client).await?,
        },
        None => sign_in_anonymously(&client).await?,
    };

    let mut response = fetch_with_access_token(&client, &session.access_token).await?;
    if response.status() == StatusCode::UNAUTHORIZED {
        session = sign_in_anonymously(&client).await?;
        response = fetch_with_access_token(&client, &session.access_token).await?;
    }

    let status = response.status();
    let body = response
        .text()
        .await
        .map_err(|error| format!("Could not read ETUZA server profile response: {error}"))?;
    if !status.is_success() {
        let detail = serde_json::from_str::<serde_json::Value>(&body)
            .ok()
            .and_then(|value| value.get("error").and_then(|value| value.as_str()).map(str::to_owned))
            .unwrap_or_else(|| body.chars().take(240).collect());
        return Err(format!("ETUZA website server sync failed (HTTP {}): {}", status.as_u16(), detail));
    }

    let envelope: ProfilesEnvelope = serde_json::from_str(&body)
        .map_err(|error| format!("ETUZA website returned invalid server profile data: {error}"))?;

    let mut profiles = Vec::new();
    let mut secure_profiles = Vec::new();
    for profile in envelope.profiles {
        if !profile.enabled
            || !is_supported_tunnel(&profile.tunnel_type)
            || !profile.dns_transport.eq_ignore_ascii_case("udp")
            || profile.id.is_empty()
            || profile.name.trim().is_empty()
            || profile.host.trim().is_empty()
        {
            continue;
        }

        let ssh_port = if profile.ssh_port == 0 { 22 } else { profile.ssh_port };
        profiles.push(ServerProfileSummary {
            id: profile.id.clone(),
            name: profile.name.clone(),
            tunnel_type: profile.tunnel_type.clone(),
            host: profile.host.clone(),
            port: profile.port,
            ssh_port,
            domain: profile.domain.clone(),
            dns_resolver: profile.dns_resolver.clone(),
            access_code_required: profile.access_code_required,
        });
        secure_profiles.push(StoredServerProfile {
            id: profile.id,
            name: profile.name,
            tunnel_type: profile.tunnel_type,
            host: profile.host,
            port: profile.port,
            ssh_port,
            domain: profile.domain,
            public_key: profile.public_key,
            ssh_host_fingerprint: profile.ssh_host_fingerprint,
            dns_transport: profile.dns_transport,
            dns_resolver: profile.dns_resolver,
            ssh_username: profile.ssh_username,
            ssh_password: profile.ssh_password,
            slipstream_connection_method: profile.slipstream_connection_method,
            slipstream_socks_username: profile.slipstream_socks_username,
            slipstream_socks_password: profile.slipstream_socks_password,
            authoritative_mode: profile.authoritative_mode,
            auto_tune: profile.auto_tune,
            slipstream_keep_alive_interval: profile.slipstream_keep_alive_interval,
            slipstream_idle_timeout_seconds: profile.slipstream_idle_timeout_seconds,
            slipstream_congestion_control: profile.slipstream_congestion_control,
            slipstream_gso: profile.slipstream_gso,
            access_code_required: profile.access_code_required,
            access_grace_seconds: profile.access_grace_seconds,
        });
    }

    Ok(ServerSyncResult {
        profiles,
        secure_profiles,
        refresh_token: session.refresh_token,
    })
}

#[cfg(test)]
mod tests {
    use super::is_supported_tunnel;

    #[test]
    fn only_the_two_supported_website_tunnels_are_accepted() {
        assert!(is_supported_tunnel("dnstt_ssh"));
        assert!(is_supported_tunnel("slipstream_ssh"));
        assert!(!is_supported_tunnel("slowdns_vless"));
        assert!(!is_supported_tunnel("hev"));
    }
}

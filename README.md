# DNSTT VPN

SSH + DNSTT UDP Android client (Flutter).

## Build

Push to `main` triggers GitHub Actions to build the APK.

Download the artifact from the Actions run page.

Repo: https://github.com/erickturwa0-netizen/dnstt-vpn

## ETUZA VPN usage dashboard

The Android client reports a connection event when the Rust TUN tunnel starts, then sends accumulated upload and download byte deltas every 60 seconds and a final report when disconnected. The dashboard aggregates those reports at https://etuza.floot.app. Usage figures only start increasing after a client build that includes usage reporting connects and reports traffic.


## ETUZA website server profile sync

The app now authenticates with Supabase using an anonymous app session and reads enabled profiles from the ETUZA website API:
`https://etuza-tunnel-plus-web.vercel.app/api/server-profiles`.

Add or update DNSTT + SSH profiles in the ETUZA admin website. A DNSTT profile must include its domain, DNSTT public key, SSH host, SSH port, SSH username/password, and UDP DNS resolver. The APK refreshes profiles through the server list refresh action and on app startup. Website-managed profiles are cached locally in encrypted Android Keystore-backed secure storage, including SSH credentials, so the server list appears immediately after app restarts. A successful website sync replaces the cache; a failed sync leaves the last successful cache available.

Slipstream profiles are supported by the Android client. Choose **SSH over Slipstream** or **SOCKS5 over Slipstream** in the website admin profile editor or Custom Configure screen.

- **SSH over Slipstream** keeps the existing SSH tunnel path.
- **SOCKS5 over Slipstream** sends each TCP CONNECT through a raw Slipstream QUIC stream, negotiates SOCKS5 with the proxy configured behind the Slipstream server, and relays the connection to the app. Enter both remote SOCKS5 username and password when authentication is required; leave both blank for a no-auth SOCKS5 service.
- The remote SOCKS5 service must be reachable through the Slipstream server's configured TCP/SOCKS backend. The app verifies the SOCKS5 handshake and TCP CONNECT to the selected DNS resolver on port 53 before marking the VPN connected.
- The Rust TUN engine carries TCP CONNECT and converts app DNS traffic to DNS-over-TCP through SOCKS5. General UDP forwarding is not provided by this TCP-only path.
- Website-managed SOCKS5 passwords are encrypted at rest with the server-side AES-256-GCM secret key, then delivered to the authenticated app and cached using Android Keystore-backed secure storage. SSH profiles remain unchanged, and DNSTT continues to use its existing path.

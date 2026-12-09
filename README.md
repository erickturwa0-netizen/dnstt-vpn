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

Slipstream + SSH profiles can still be managed on the website, but the current Android tunnel engine only connects DNSTT + SSH; Slipstream engine integration is a separate app update.

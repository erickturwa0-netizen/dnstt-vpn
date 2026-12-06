# DNSTT VPN

SSH + DNSTT UDP Android client (Flutter).

## Build

Push to `main` triggers GitHub Actions to build the APK.

Download the artifact from the Actions run page.

Repo: https://github.com/erickturwa0-netizen/dnstt-vpn

## ETUZA VPN usage dashboard

The Android client reports a connection event when the Rust TUN tunnel starts, then sends accumulated upload and download byte deltas every 60 seconds and a final report when disconnected. The dashboard aggregates those reports at https://etuza.floot.app. Usage figures only start increasing after a client build that includes usage reporting connects and reports traffic.

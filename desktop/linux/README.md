# ETUZA Tunnel Plus — Linux desktop

This Tauri 2 client shares the Rust tunnel core and .etuza profile file format
with Android and Windows. The Linux native TUN implementation is supplied by
the shared Rust crate.

## Build

On Ubuntu 24.04, install the Tauri prerequisites:

```bash
sudo apt-get install -y build-essential curl wget file libssl-dev libxdo-dev \
  libayatana-appindicator3-dev librsvg2-dev patchelf libwebkit2gtk-4.1-dev
```

Then:

```bash
cd desktop/linux
npm install
npm run tauri -- icon app-icon.svg --output src-tauri/icons
npm run tauri -- build
```

The CI workflow builds the x86_64 Debian and AppImage packages.

## Linux TUN permissions

Preparing the L3 `etuza0` interface requires root or `CAP_NET_ADMIN`.
The current Prepare action only creates the interface and starts packet I/O.
It intentionally does not assign addresses, DNS settings, gateways or routes.

## Current limitations

The Connect action remains disabled. The client still needs website profile
sync, secure SSH credential storage, the local DNSTT + SSH and Slipstream + SSH
transport services, route setup and cleanup, and end-to-end traffic tests.
The shared packet engine currently forwards TCP and IPv4 DNS/53 only; general
UDP forwarding is not implemented.

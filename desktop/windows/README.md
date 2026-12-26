# ETUZA Tunnel Plus — Windows

This is the first Windows desktop shell in the existing `dnstt-vpn` repository. It uses Tauri 2 + Rust and does not replace or modify the Android client.

## Build targets

- `i686-pc-windows-msvc` — Windows 32-bit (x86)
- `x86_64-pc-windows-msvc` — Windows 64-bit (x64)
- `aarch64-pc-windows-msvc` — Windows ARM64

The official Tauri Windows installer documentation describes these targets. ARM64 builds require the Visual Studio C++ ARM64 build tools on the runner.

## Local prerequisites

- Windows 10/11
- Microsoft C++ Build Tools (Desktop development with C++)
- Microsoft Edge WebView2 Runtime
- Rust stable MSVC toolchain
- Node.js LTS and npm

## Build

From this directory:

```powershell
npm install
rustup target add i686-pc-windows-msvc x86_64-pc-windows-msvc aarch64-pc-windows-msvc
npm run tauri -- build --target x86_64-pc-windows-msvc
```

Choose the other target triple to build x86 or ARM64.

## Current implementation status

- [x] Tauri 2 Windows desktop shell
- [x] Separate target triples for x86, x64 and ARM64
- [ ] CI artifact builds verified on GitHub Actions
- [ ] Shared website profile client
- [ ] Secure Windows credential storage
- [ ] Windows TUN adapter lifecycle and privilege handling
- [ ] Shared Rust tunnel engine integration
- [ ] DNSTT + SSH connection tests
- [ ] Slipstream + SSH connection tests
- [ ] Traffic counters and reconnect handling

**Important:** the current screen is a UI scaffold only. It deliberately does not claim to establish a VPN connection. The Android Rust crate currently exposes an Android JNI entry point and uses an Android-owned TUN file descriptor; Windows needs a platform-neutral core API and a Windows TUN adapter before the tunnel can be marked functional. Preserve the existing Android JNI boundary while extracting shared transport and packet-processing logic.

The current TCP/SOCKS5 Slipstream path is TCP-only; do not advertise general UDP forwarding until implemented and tested.

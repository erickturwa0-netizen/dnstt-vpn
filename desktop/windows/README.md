# ETUZA Tunnel Plus — Windows

This is the first Windows desktop client in the existing `dnstt-vpn` repository. It uses Tauri 2 + Rust and does not replace the Android client.

## Shared Rust foundation

The platform-neutral crate is `rust/etuza-tunnel-core`. It defines the supported tunnel modes (`dnstt_ssh` and `slipstream_ssh`) and validates the local SOCKS5 endpoint, port and MTU. The Android JNI adapter now validates its settings through this crate, and the Windows Tauri backend exposes the same validation contract.

This is the first extraction step, not yet the shared packet/tunnel engine. Android continues to own its JNI boundary and TUN file descriptor. Windows still needs a native TUN adapter and integration with the actual DNSTT/Slipstream transports.

## Build targets

- `i686-pc-windows-msvc` — Windows 32-bit (x86)
- `x86_64-pc-windows-msvc` — Windows 64-bit (x64)
- `aarch64-pc-windows-msvc` — Windows ARM64

These are configured CI targets; do not treat an architecture as released until its GitHub Actions build and runtime tests pass. ARM64 builds require the Visual Studio C++ ARM64 build tools on the runner.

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
npm run tauri -- icon app-icon.svg --output src-tauri/icons
rustup target add i686-pc-windows-msvc x86_64-pc-windows-msvc aarch64-pc-windows-msvc
npm run tauri -- build --target x86_64-pc-windows-msvc
```

Choose the other target triple to build x86 or ARM64.

## Current implementation status

- [x] Tauri 2 Windows desktop shell
- [x] Shared platform-neutral tunnel configuration types and validation
- [x] Shared IPv4/IPv6 UDP destination-port parser with fragment and extension-header checks
- [x] Shared asynchronous SOCKS5 CONNECT transport for IPv4/IPv6 targets
- [x] ETUZA SVG source icon and CI generation of Windows icon assets
- [x] Android TCP relay and DNS-over-TCP paths now use the shared SOCKS5 transport
- [x] Android Slipstream QUIC fallback classification now uses the shared packet parser
- [x] Android JNI adapter uses the shared configuration validator
- [x] Windows backend exposes the shared configuration validator
- [x] CI matrix configured for x86, x64 and ARM64
- [x] CI triggers when the shared core or Android Rust adapter changes
- [ ] Shared core TCP relay/copy engine and complete packet-processing pipeline (SOCKS5 handshake and UDP classification are shared so far)
- [ ] CI artifact builds verified on GitHub Actions
- [ ] Shared website profile client
- [ ] Secure Windows credential storage
- [ ] Windows TUN adapter lifecycle and privilege handling
- [ ] DNSTT + SSH Windows connection tests
- [ ] Slipstream + SSH Windows connection tests
- [ ] Traffic counters and reconnect handling

**Important:** the current screen is still a shell, not a working VPN. The shared crate currently validates configuration only; it does not create a tunnel. The Android Rust crate uses an Android-owned TUN file descriptor, so Windows needs its own adapter before the packet engine can run there.

The current TCP/SOCKS5 Slipstream path is TCP-only; do not advertise general UDP forwarding until implemented and tested.

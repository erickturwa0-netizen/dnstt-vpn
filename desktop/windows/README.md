# ETUZA Tunnel Plus — Windows

This is the Windows desktop client in the existing dnstt-vpn repository. It uses Tauri 2 + Rust and does not replace the Android client.

## Shared Rust foundation

The platform-neutral crate is rust/etuza-tunnel-core. It defines the supported tunnel modes (dnstt_ssh and slipstream_ssh), validates tunnel configuration and implements shared IPv4/IPv6 packet inspection and SOCKS5 CONNECT transport.

The shared PacketDevice trait defines the minimal Layer-3 packet I/O contract. The shared packet_engine module uses netstack-smoltcp to accept IPv4/IPv6 TCP flows from any PacketDevice, relay them through an existing local SOCKS5 endpoint, and forward IPv4 DNS/53 using DNS-over-TCP. Android continues to own its JNI boundary and TUN file descriptor and still uses its existing, separately tuned engine. Windows uses its Wintun adapter. Linux now has a native TUN adapter. iOS still needs its Packet Tunnel Provider bridge.

## Build targets

- i686-pc-windows-msvc — Windows 32-bit (x86)
- x86_64-pc-windows-msvc — Windows 64-bit (x64)
- aarch64-pc-windows-msvc — Windows ARM64

These are configured CI targets; do not treat an architecture as released until its GitHub Actions build and runtime tests pass.

## Wintun driver

The Windows installer bundles the official signed Wintun 0.14.1 DLL for the target architecture. CI downloads the archive from wintun.net, verifies its published SHA-256 digest, selects the x86, AMD64 or ARM64 DLL and includes the upstream license file.

Wintun is loaded from the installed app resources folder. Creating an adapter may require Administrator privileges. The current Prepare Wintun action opens or creates the ETUZA adapter, sets its MTU and starts a packet session.

**Safety boundary:** the current adapter preparation does not install IP addresses, DNS, gateways or routes. It therefore does not redirect traffic and is not a working VPN by itself. The shared packet-device interface exposes send and receive methods for the future Windows packet engine.

## Local prerequisites

- Windows 10/11
- Microsoft C++ Build Tools (Desktop development with C++)
- Microsoft Edge WebView2 Runtime
- Rust stable MSVC toolchain
- Node.js 22 and npm
- PowerShell 7 or Windows PowerShell 5.1

## Build

From the repository root, fetch the official Wintun DLL for the target and then build the desktop client:

```powershell
./scripts/fetch-wintun.ps1 -Target x86_64-pc-windows-msvc
cd desktop/windows
npm install
npm run tauri -- icon app-icon.svg --output src-tauri/icons
npm run tauri -- build --target x86_64-pc-windows-msvc
```

Choose i686-pc-windows-msvc or aarch64-pc-windows-msvc for the other targets.

## Implementation status

- [x] Tauri 2 Windows desktop shell
- [x] Shared platform-neutral configuration and packet-device contracts
- [x] Shared IPv4/IPv6 UDP destination-port parser
- [x] Shared asynchronous SOCKS5 CONNECT transport for IPv4/IPv6 targets
- [x] ETUZA Custom Config .etuza import/export on Windows
- [x] Official Wintun DLL download, SHA-256 verification and installer resource packaging in CI
- [x] Windows adapter open/create, MTU setup and packet-session lifecycle
- [x] Windows TUN packet send/receive adapter methods
- [x] Shared smoltcp TCP packet engine and local SOCKS5 relay
- [x] Shared IPv4 DNS/53 interception and DNS-over-TCP forwarding
- [x] CI matrix configured for x86, x64 and ARM64
- [ ] Wire the shared packet engine into Windows and Linux local DNSTT/Slipstream SOCKS5 transport services
- [ ] Website server-profile client and secure Windows credential storage
- [ ] Safe interface address, DNS and route configuration with route rollback
- [ ] DNSTT + SSH Windows connection tests
- [ ] Slipstream + SSH Windows connection tests
- [ ] Traffic counters, reconnect and kill-switch behavior
- [x] Linux TUN adapter (open/close interface and packet I/O contract)
- [ ] iOS Network Extension / Packet Tunnel provider bridge

**Important:** the current screen is not an internet-ready VPN. Preparing Wintun only proves that a virtual interface and packet session can be created. The shared TCP packet engine is implemented as a reusable core module, but the Windows app does not yet start it from a complete Windows DNSTT/SSH or Slipstream/SSH transport service. The Connect action must stay disabled until that transport, DNS policy, route lifecycle and runtime tests are complete.

The existing Slipstream SOCKS5-over-QUIC path is TCP-only; do not advertise general UDP forwarding until implemented and tested.

# ETUZA Tunnel Plus — macOS Desktop

This is the macOS desktop client in the same ETUZA development branch as the
Android, Windows and Linux clients. It uses Tauri 2 + Rust and shares the
versioned `.etuza` profile format and platform-neutral Rust core. The
integrated desktop branch is `feature/windows-desktop-tauri`.

## Build architecture

The CI workflow builds one universal macOS application containing both:
- `x86_64-apple-darwin` — Intel Macs
- `aarch64-apple-darwin` — Apple Silicon Macs (M-series)

The output is an unsigned universal `.dmg`. Production distribution still
requires Apple Developer signing and notarization.

## macOS utun adapter

The shared core's `macos_tun` module creates a layer-3 utun interface using
the Rust `tun` crate. macOS assigns the interface name (for example, utunN).
The adapter exposes packet send/receive/shutdown through the shared
`PacketDevice` trait.

**Safety boundary:** the current prepare action only opens the virtual
interface. It does not set IP addresses, DNS resolvers, gateways, policy
rules or routes. It does not redirect traffic and is not a working VPN by
itself. macOS may reject direct utun creation depending on the app's
permissions and Network Extension entitlements.

## Shared tunnel protocols

The cross-platform configuration accepts only:
- `dnstt_ssh`
- `slipstream_ssh`

SlowDNS VLESS, Hev, Booster and SuperDNS are not part of this client.

## Build locally

Requirements: macOS 12 or later, Xcode Command Line Tools, Rust stable,
Node.js 22 and npm.

From the repository root:

```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
cd desktop/macos
npm install
npm run tauri -- icon app-icon.svg --output src-tauri/icons
npm run tauri -- build --target universal-apple-darwin --bundles dmg
```

## Implementation status

- [x] Tauri 2 macOS desktop shell
- [x] Universal Intel + Apple Silicon build configuration
- [x] Shared `.etuza` profile import/export
- [x] macOS utun adapter foundation and packet-device contract
- [x] CI build/test workflow
- [ ] Apple Developer signing and notarization
- [ ] macOS-approved VPN permission / Network Extension packaging
- [ ] Website server-profile client and secure credential storage
- [ ] Local DNSTT + SSH or Slipstream + SSH transport services
- [ ] Connect the packet engine to the local SOCKS5 transport
- [ ] Safe interface addressing, DNS and route configuration with rollback
- [ ] End-to-end TCP/DNS/traffic tests on Intel and Apple Silicon Macs

The Connect control must remain disabled until the transport, route lifecycle
and real traffic tests are complete.

The current shared packet engine relays TCP over SOCKS5 and handles IPv4
DNS/53 over DNS-over-TCP. Other UDP is not currently forwarded. The
Slipstream SOCKS5-over-QUIC path is TCP-only.

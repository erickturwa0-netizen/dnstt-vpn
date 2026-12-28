# ETUZA cross-platform packet devices

The shared Rust core defines the `PacketDevice` contract and TCP/DNS packet
engine. Native adapters are kept separate because each operating system
provides different tunnel permissions and packet I/O APIs.

| Platform | Native packet interface | State |
| --- | --- | --- |
| Android | Android `VpnService` + JNI TUN FD | Existing implementation preserved |
| Windows | Wintun | Adapter/session foundation; route setup and transport bootstrap remain |
| Linux | `/dev/net/tun` via Rust `tun` crate | Adapter foundation; route setup and transport bootstrap remain |
| macOS | `utun` via Rust `tun` crate | Adapter foundation; route setup and transport bootstrap remain |
| iOS | Network Extension `NEPacketTunnelFlow` | Swift provider + Rust C ABI bridge scaffold |

The shared `.etuza` profile is independent of these native adapters. It
describes public tunnel settings and deliberately omits SSH/SOCKS passwords.

## macOS desktop

The macOS desktop project builds a universal Tauri application for Intel
(`x86_64`) and Apple Silicon (`aarch64`) Macs. Its TUN adapter uses macOS
`utun` through the Rust `tun` crate. The current adapter only opens and
closes the virtual interface; it does not assign IP addresses, DNS, gateways
or routes and it does not redirect internet traffic.

The GitHub Actions validation artifact is an unsigned universal `.dmg`.
A production distribution still needs Apple signing/notarization and an
end-to-end tested connection manager.

## iOS requirements

Apple requires a separate Packet Tunnel Provider app-extension target and
the Network Extension entitlement. The extension uses
`NEPacketTunnelFlow.readPackets` and `writePackets`; Android's raw TUN file
descriptor is not reused on iOS.

The Rust C ABI bridge is built on macOS CI for ARM64 iPhone/iPad and Apple
Silicon simulator targets. The generated static libraries are CI artifacts.
The current repository does not include an Xcode project, containing-app
`NETunnelProviderManager` screen, App ID, Apple provisioning profile or
signing identity, so this source code is not yet a signed IPA.

Do not set `transport_ready=true` in the iOS provider configuration until
the app has implemented and started the local DNSTT + SSH or Slipstream + SSH
service and has verified that the local SOCKS5 endpoint is listening.

## Packet engine limits

The current shared packet engine relays TCP over SOCKS5 and handles IPv4
DNS/53 over DNS-over-TCP. Other UDP is not currently forwarded. A functional
VPN release requires end-to-end protocol transport, DNS and route configuration,
route rollback, reconnect/error handling, traffic tests and device testing.

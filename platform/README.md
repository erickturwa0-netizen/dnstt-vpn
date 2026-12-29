# ETUZA cross-platform packet devices

ETUZA uses **one repository, one shared Rust packet core and one portable
`.etuza` profile format**, with a native application and packet interface
for each supported operating system. A single installer cannot run on every
OS; GitHub Actions builds a separate package for each OS and CPU architecture.

## Operating-system and tablet coverage

| Device / OS | ETUZA app and packet interface | Architectures / status |
| --- | --- | --- |
| Android phones and Android tablets | Same Android APK; Android `VpnService` + JNI TUN FD | ARMv7, ARM64 and x86_64 targets; universal APK build still needs a passing full CI run |
| Windows PCs and Windows tablets | Same Windows desktop app; Wintun | x86 (32-bit), x64 and ARM64 installer targets |
| Linux PCs and Linux-based tablets | Same Linux desktop app; `/dev/net/tun` | x64 `.deb`/AppImage desktop build; x86, ARMv7 and ARM64 currently have core cross-checks only |
| macOS computers | macOS desktop app; `utun` | Universal Intel x86_64 + Apple Silicon ARM64 `.dmg` validation target |
| iPhone and iPad (iOS/iPadOS) | SwiftUI host app + Packet Tunnel Provider + Rust C ABI bridge | Host app and extension project are generated with XcodeGen; unsigned simulator build is validated in CI; Apple signing/provisioning and live tunnel transport remain |
| ChromeOS tablets / Chromebooks | Android APK or Linux environment may be available depending on device policy | Not independently validated; do not advertise as supported yet |
| Fire OS tablets | Android-derived platform, but Amazon-specific compatibility has not been tested | Not independently validated |

Android tablets use the same Android application as Android phones; there is
no separate "Android tablet OS" build. Likewise Windows tablets use the Windows
build. iPads run iPadOS and need Apple's Packet Tunnel integration; they do
not install the macOS `.dmg`.


## Website server profile synchronization

Android already loads enabled profiles from the ETUZA website API through
the **Update Servers** action and refreshes the list on app startup. Windows,
Linux and macOS desktop clients now use the same website endpoint and Supabase
anonymous app session. Their **Update Servers** control also runs at startup
and when pressed manually. Only enabled DNSTT + SSH and Slipstream + SSH
profiles using UDP DNS are listed; disabled or unsupported profile types are
not shown.

The desktop sync command returns display metadata to the WebView, not SSH or
SOCKS5 passwords. The anonymous app refresh token and complete website-managed
profiles are stored in the native operating-system credential store: Windows
Credential Manager, macOS Keychain or Linux Secret Service. Profiles disabled
or removed on the website are removed from that local secure profile vault.
The VPN transport, IP/DNS settings and route management remain separate work
and are not activated by a successful server-list update. Linux desktop builds
include the DBus development package for the Secret Service integration.

The iPhone/iPad host app and Packet Tunnel extension are now present in the
XcodeGen project under platform/ios. The SwiftUI app provides Update Servers,
uses the same website API and stores full profile credentials in iOS Keychain.
The unsigned simulator app and extension are built by CI. A signed iPhone/iPad
install still requires Apple's App ID, Network Extension provisioning profile
and signing identity. VPN Connect remains unavailable until the local
DNSTT/SSH or Slipstream/SSH transport service and SOCKS5 endpoint are integrated
and tested on real iOS/iPadOS devices.

## Shared core

The shared Rust core defines the `PacketDevice` contract and TCP/DNS packet
engine. Native adapters are kept separate because each operating system
provides different tunnel permissions and packet I/O APIs.

| Platform | Native packet interface | State |
| --- | --- | --- |
| Android | Android `VpnService` + JNI TUN FD | Existing implementation preserved |
| Windows | Wintun | Adapter/session foundation; route setup and transport bootstrap remain |
| Linux | `/dev/net/tun` via Rust `tun` crate | Adapter foundation; route setup and transport bootstrap remain |
| macOS | `utun` via Rust `tun` crate | Adapter foundation; route setup and transport bootstrap remain |
| iOS/iPadOS | Network Extension `NEPacketTunnelFlow` | Swift provider + Rust C ABI bridge scaffold |

The shared `.etuza` profile is independent of these native adapters. It
describes public tunnel settings and deliberately omits SSH/SOCKS passwords.
The only supported tunnel modes remain `dnstt_ssh` and `slipstream_ssh`.

## macOS desktop

The macOS desktop project builds a universal Tauri application for Intel
(`x86_64`) and Apple Silicon (`aarch64`) Macs. Its TUN adapter uses macOS
`utun` through the Rust `tun` crate. The current adapter only opens and
closes the virtual interface; it does not assign IP addresses, DNS, gateways
or routes and it does not redirect internet traffic.

The GitHub Actions validation artifact is an unsigned universal `.dmg`.
A production distribution still needs Apple signing/notarization and an
end-to-end tested connection manager.

## iOS / iPadOS requirements

Apple requires a separate Packet Tunnel Provider app-extension target and
the Network Extension entitlement. The extension uses
`NEPacketTunnelFlow.readPackets` and `writePackets`; Android's raw TUN file
descriptor is not reused on iOS or iPadOS.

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

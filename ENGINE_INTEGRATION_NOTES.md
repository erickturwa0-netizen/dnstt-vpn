# ETUZA TUNNEL PLUS — Native VPN engine status

## Active data path

`Android VpnService TUN` → `Rust netstack-smoltcp engine (JNI)` → `local SOCKS5 127.0.0.1:10880` → `JSch SSH direct-tcpip` → `DNSTT local TCP stream 127.0.0.1:2222` → `DNSTT over DNS/UDP`.

- The outer DNSTT transport remains **DNS over UDP** using the resolver selected in the profile (normally `8.8.8.8:53`).
- DNSTT's local raw TCP listener remains `127.0.0.1:2222`; SSH authenticates through this local stream.
- The local SSH SOCKS5 proxy remains `127.0.0.1:10880` (or the configured profile port). SSH authentication and SOCKS5 CONNECT are unchanged.
- Hev native library, Hev JNI calls, Hev config and Hev TUN worker have been removed.
- The Android TUN descriptor is duplicated and transferred to the Rust JNI engine. Rust owns and closes that duplicated descriptor; Android retains and closes the original `ParcelFileDescriptor`.
- Rust uses `netstack-smoltcp` for the TCP stack and opens a SOCKS5 CONNECT stream for each TCP flow.
- DNS packets arriving as IPv4 UDP to destination port 53 are intercepted by Rust. A bounded DNS work channel holds up to 50 queued queries and 20 exchanges run concurrently. Each query is sent as a length-prefixed DNS-over-TCP exchange to the same resolver through SOCKS5 CONNECT and the existing SSH direct-tcpip channel; the DNS response is returned to the device as a UDP packet.
- Other UDP traffic is not transported over this TCP-only SSH SOCKS5 path. Apps that can fall back to TCP may continue; UDP-only calls, QUIC or games are not guaranteed.
- The Android VPN app is excluded from its own VPN so DNSTT's outer DNS/UDP socket and SSH session do not loop into TUN.
- The Rust shared library is built for ARMv7 and ARM64 in GitHub Actions and packaged from `android/app/src/main/jniLibs`.

## DNS and transport terminology

There are two separate layers:

1. **DNSTT transport:** DNS over UDP from the phone to the configured resolver. This remains UDP.
2. **App DNS forwarding:** DNS starts as UDP inside the Android TUN, then is carried as DNS-over-TCP inside the SSH SOCKS5 connection so it can traverse the TCP-only SSH channel.

The second layer does not change the outer DNSTT transport.

## Connection status and validation

- DNSTT startup, SSH authentication, SOCKS5 listener startup and Rust engine startup are separate stages.
- A successful CI build verifies compilation and APK packaging only. It does not prove that the configured server accepts SSH forwarding or that application internet traffic works.
- Physical-device tests must verify DNS resolution, HTTPS upload/download, TCP reconnects, and WhatsApp/Telegram message send/receive. UDP-only features require a separate UDP-capable transport.
- Do not report the tunnel as internet-ready based only on the Android TUN interface being established.

## DNS concurrency tuning

The Rust app-DNS forwarding engine uses 20 concurrent DNS workers and a bounded DNS work channel capacity of 50. These settings apply to app DNS packets inside the Android TUN; they do not alter the separate Go Mobile DNSTT client's outer DNS/UDP transport.


## Windows packet adapter status

- The Windows desktop target loads the official signed Wintun DLL from the application's bundled resources.
- The runtime can open or create the ETUZA adapter, set MTU, start/stop a Wintun session, and expose non-blocking receive plus packet-send methods through the shared PacketDevice contract.
- Adapter creation may require an elevated Windows process. The UI surfaces this requirement rather than claiming that a normal-user session has elevated rights.
- The current preparation command deliberately does not set adapter IP addresses, DNS, gateways or routes. That prevents a partially integrated packet engine from taking over or interrupting the host's normal internet route.
- Wintun packet I/O is not yet connected to a Windows TCP stack, the shared SOCKS5 relay, DNSTT + SSH, or Slipstream + SSH. The app must keep Connect disabled until this full path and route rollback are implemented and runtime-tested.
- Windows CI must use the official Wintun 0.14.1 archive, verify its upstream SHA-256 digest, and bundle only the target-specific x86, AMD64 or ARM64 signed DLL with its license.

## Cross-platform packet-device contract

The shared Rust core now defines a synchronous Layer-3 PacketDevice trait with send, non-blocking receive and shutdown operations. Windows implements this contract using Wintun. Linux will implement it with /dev/net/tun; iOS will adapt the NetworkExtension NEPacketTunnelFlow packet read/write APIs. The trait itself does not configure routes, DNS or platform permissions.


## Shared smoltcp packet engine

A new `rust/etuza-tunnel-core/src/packet_engine.rs` module contains a platform-neutral userspace TCP packet engine built on the same netstack-smoltcp crate already used by Android.

- Accepts a generic `PacketDevice` implementation; the engine itself does not own or configure an OS TUN.
- Parses IPv4 UDP/53 packets and forwards their DNS payload over TCP/53 through the caller-provided local SOCKS5 endpoint, then returns a correctly checksummed IPv4 UDP reply packet.
- Feeds other TCP packets into the smoltcp stack and relays accepted TCP streams through SOCKS5 CONNECT.
- Deliberately does not forward non-DNS UDP; general UDP forwarding is unsupported by the current TCP-only transport.
- Tracks upload/download bytes and TCP/DNS failure counters.
- The Android JNI entry point and its existing DNSTT/Slipstream-specific engine remain unchanged. This shared module is an additional reusable core path and must be integrated/tested per-platform before use.

The Windows desktop Connect command now starts the bundled DNSTT or Slipstream process, opens pinned SSH/SOCKS5, starts this shared packet engine on Wintun, then installs split routes and tunnel DNS transactionally. Disconnect stops the packet engine and SSH/DNS underlay before restoring host routes/DNS and closing Wintun. The UI disables Connect while the server list is being refreshed or cleanup has warned.
This is an integrated source-code path, not yet proof of internet connectivity: Windows CI must build the x86, x64 and ARM64 installers, then physical Windows hosts must verify DNS, HTTPS transfer, route restoration, sleep/wake and privilege handling.


## Linux TUN adapter

- `rust/etuza-tunnel-core/src/linux_tun.rs` implements the shared PacketDevice trait using the Rust `tun` crate.
- It creates a non-persistent L3 interface, sets only the MTU and link-up state, and exposes packet send / non-blocking receive.
- It does not assign addresses, DNS servers, gateways or routes. Linux device creation requires root privileges or CAP_NET_ADMIN.
- Dropping the interface closes the device descriptor; runtime removal still needs testing on a real Linux host.
- CI checks x86, x64, ARMv7 and ARM64; x64 runs unit tests, cross-architecture jobs run compile checks.
- The Linux desktop Connect command now loads the selected website profile from the OS Secret Service vault, starts the bundled DNSTT or Slipstream underlay, authenticates pinned SSH, exposes local SOCKS5, starts the shared packet engine and only then installs split routes and DNS. Disconnect stops transport before rolling back the route/DNS lease and closing the TUN device.
Linux CI covers the x64 desktop package and the shared Rust core/transport/route tests. Runtime still requires a real Linux host with /dev/net/tun, CAP_NET_ADMIN/root and a working systemd-resolved service.

## iOS Network Extension boundary

Apple's Packet Tunnel Provider must implement the iOS VPN extension and use NEPacketTunnelFlow read/write packet APIs; the Swift extension cannot assume access to a raw file descriptor. It also requires the Network Extension entitlement and a separate packet-tunnel app extension target. Keep this as an iOS-specific adapter and do not reuse the Android JNI FD mechanism.

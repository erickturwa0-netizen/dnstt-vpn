# ETUZA TUNNEL PLUS — Native VPN engine status

## Active data path

ETUZA's Android VPN data plane is being migrated to:

`Android VpnService TUN` → `Rust tun2proxy (userspace TCP/IP stack)` → `local SOCKS5 CONNECT` → `JSch SSH direct-tcpip` → `DNSTT raw TCP stream` → `DNSTT over DNS/UDP`.

- DNSTT is the tunnel protocol.
- UDP is the DNS carrier; the client tries the profile resolver `8.8.8.8:53` first and falls back to `169.255.187.58:53` if DNSTT startup/handshake fails.
- DNSTT's local raw TCP listener is `127.0.0.1:2222`.
- SSH authenticates through that local DNSTT stream.
- The local SOCKS5 listener is `127.0.0.1:1080` (or the configured profile port).
- Rust `tun2proxy` v0.8.7 is built as `libtun2proxy.so` for ARMv7 and ARM64 and called from Kotlin through its documented JNI class signature.
- Kotlin retains Android `VpnService` lifecycle only; it does not parse or forward TUN TCP packets.
- The old hand-written Kotlin TCP packet state machine is not used by the active data path.
- Slipstream and Hev are not part of this active data path and must not be reintroduced.

## TUN forwarding engine

The Android app uses `tun2proxy` v0.8.7 from `https://github.com/tun2proxy/tun2proxy` (MIT), built as `libtun2proxy.so` for `armeabi-v7a` and `arm64-v8a` by GitHub Actions. The native engine is invoked through the upstream JNI entry points exposed by `com.github.shadowsocks.bg.Tun2proxy`.

The Rust engine receives a duplicated Android TUN descriptor and runs on a dedicated worker thread. The service retains the original `ParcelFileDescriptor`; the duplicate is closed after the native run exits. The Rust engine is configured with the local SSH SOCKS5 endpoint and virtual DNS so DNS names can be resolved through the proxy's TCP CONNECT path.

## Important protocol limitation

The Rust engine supports SOCKS5 UDP associate, but the current ETUZA SSH SOCKS5 relay implements RFC 1928 `CONNECT` only and does not implement `UDP ASSOCIATE`. Therefore general application UDP (for example QUIC or other UDP-only app traffic) is not yet tunneled. `--dns virtual` handles app DNS requests by resolving names through the proxy path; it does not provide general UDP transport.

The DNSTT client's own DNS/UDP socket is created by the ETUZA app, which is excluded from its own VPN. Application DNS is intercepted by Rust virtual DNS and resolved over the SOCKS5 TCP path.

## Requested DNS concurrency tuning

Target values requested for the native DNSTT engine are 20 DNS query workers and a DNS work channel capacity of 50. These values must be implemented in the DNSTT transport itself (and measured under load); they must not be represented as active settings merely by adding Kotlin constants. The currently bundled Go mobile client has a single DNS send loop and a poll channel capacity of 16, so it does not expose these requested controls. The Go client is scheduled for replacement by the Rust DNSTT client; apply worker=20 and channel=50 to that Rust transport when its query scheduling/response path is integrated. Do not claim this tuning is active until the Rust implementation and device tests confirm it.

Do not label the VPN as fully internet-connected solely because TUN, DNSTT, SSH, or the SOCKS listener started. A real end-to-end traffic check is required.

## Remaining release checks

1. Confirm the GitHub Actions job builds the Rust `libtun2proxy.so` and the universal APK for ARMv7 + ARM64.
2. Install and test on a physical Android device.
3. Verify TCP HTTPS traffic in both directions through DNSTT → SSH → SOCKS5 → Rust tun2proxy.
4. Implement a UDP-capable remote relay before claiming WhatsApp/Telegram/QUIC UDP support.
5. Connect live traffic counters to gVisor statistics; do not display fabricated speed values.
6. Verify disconnect/reconnect, descriptor cleanup, and resolver behavior on mobile networks.

A successful CI build is not proof of real-world VPN traffic. Do not publish a release as fully working until the device checks above pass.

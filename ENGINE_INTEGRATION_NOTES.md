# ETUZA TUNNEL PLUS — Native VPN engine status

## Active data path

ETUZA's Android VPN data plane is being migrated to:

`Android VpnService TUN` → `gVisor tun2socks (TCP/IP stack)` → `local SOCKS5 CONNECT` → `JSch SSH direct-tcpip` → `DNSTT raw TCP stream` → `DNSTT over DNS/UDP`.

- DNSTT is the tunnel protocol.
- UDP is the DNS carrier; the resolver is currently `8.8.8.8:53` only.
- DNSTT's local raw TCP listener is `127.0.0.1:2222`.
- SSH authenticates through that local DNSTT stream.
- The local SOCKS5 listener is `127.0.0.1:1080` (or the configured profile port).
- The old hand-written Kotlin TCP packet state machine is no longer started by the VPN service.
- Slipstream and Hev are not part of this active data path and must not be reintroduced.

## TUN forwarding engine

The Android app uses `github.com/xjasonlyu/tun2socks/v2` pinned to `v2.7.0`, which uses the gVisor TCP/IP stack. Its upstream license is MIT; preserve the upstream LICENSE notice when redistributing.

The small gomobile wrapper is in `android/tun2socks-mobile`. The GitHub Actions workflow builds `android/app/libs/etuzatun.aar` for Android and verifies ARMv7 and ARM64 before Flutter builds the APK. The AAR is generated in CI rather than committed to the repository.

The wrapper receives a duplicated Android TUN file descriptor. The Go engine owns and closes that duplicate; Android retains the original `ParcelFileDescriptor` until service shutdown.

## Important protocol limitation

The current ETUZA SSH SOCKS5 relay implements RFC 1928 `CONNECT` only. It does not implement `UDP ASSOCIATE`. Therefore the gVisor stack can provide a robust TCP/IP data path, but general application UDP (for example QUIC or other UDP-only app traffic) is not yet tunneled.

On Android 13 and later, the configured system DNS resolver route is excluded from TUN so app DNS can still resolve while the SSH relay lacks UDP support. This means system DNS queries use the underlying network, outside the DNSTT tunnel. The DNSTT client's own DNS/UDP socket is created by the ETUZA app, which is excluded from its own VPN.

Do not label the VPN as fully internet-connected solely because TUN, DNSTT, SSH, or the SOCKS listener started. A real end-to-end traffic check is required.

## Remaining release checks

1. Confirm the GitHub Actions job builds the gomobile AAR and the universal APK for ARMv7 + ARM64.
2. Install and test on a physical Android device.
3. Verify TCP HTTPS traffic in both directions through DNSTT → SSH → SOCKS5 → gVisor.
4. Implement a UDP-capable remote relay before claiming WhatsApp/Telegram/QUIC UDP support.
5. Connect live traffic counters to gVisor statistics; do not display fabricated speed values.
6. Verify disconnect/reconnect, descriptor cleanup, and resolver behavior on mobile networks.

A successful CI build is not proof of real-world VPN traffic. Do not publish a release as fully working until the device checks above pass.

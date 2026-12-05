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

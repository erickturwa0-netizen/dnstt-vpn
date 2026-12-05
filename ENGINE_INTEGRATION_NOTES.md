# ETUZA TUNNEL PLUS — Native VPN engine status

## Active data path

`Android VpnService TUN` → `Rust tun2proxy v0.8.7` → `local SOCKS5 127.0.0.1:10880` → `JSch SSH direct-tcpip` → `DNSTT raw TCP stream` → `DNSTT over DNS/UDP`.

- DNSTT outer transport is DNS/UDP to the selected profile resolver.
- The current DNSTT client retries the configured resolver three times; it does not silently change the profile resolver.
- DNSTT's local raw TCP listener is `127.0.0.1:2222`.
- SSH authenticates through that local DNSTT stream.
- The local SOCKS5 listener remains `127.0.0.1:10880`.
- Rust `tun2proxy` v0.8.7 is built as `libtun2proxy.so` for ARMv7 and ARM64 and invoked through `com.github.shadowsocks.bg.Tun2proxy`.
- Kotlin owns Android `VpnService` lifecycle and starts/stops the native TUN engine. It does not run a second packet reader on the same TUN descriptor.
- Slipstream and Hev are not part of this active data path.

## DNS and UDP behavior

The native engine is started with:

```text
--proxy socks5://127.0.0.1:10880 --dns over-tcp --dns-addr 8.8.8.8
```

Android application DNS arrives at the TUN interface as UDP. `tun2proxy --dns over-tcp` converts those DNS requests to TCP and sends them through SOCKS5 CONNECT, then SSH `direct-tcpip`, to the configured resolver.

There is no remote UDPGW, no FWD_UDP probe, and no SSH shell/exec requirement. The build intentionally omits the optional tun2proxy `udpgw` feature and does not pass `--udpgw-server`.

**General application UDP is not carried by this transport.** DNS is the special UDP protocol translated to TCP. Other UDP traffic, including QUIC and voice/game traffic, is not relayed when the proxy is TCP-only. The app must not claim that WhatsApp calling, QUIC or arbitrary UDP is working without a separately deployed compatible UDP transport.

## SSH SOCKS relay

The SOCKS relay uses two independent directions. When the client upload stream ends, it sends SSH channel EOF by closing the channel output stream; it must not disconnect the entire SSH channel until the remote response stream has also ended. This preserves HTTPS responses and long-lived TCP traffic.

Upload/download counters are based on bytes actually moved across the SOCKS/SSH streams. A started TUN worker is not proof of internet reachability.

## Release checks

1. Build `libtun2proxy.so` for ARMv7 and ARM64 with the optional UDPGW feature disabled.
2. Run `flutter analyze` and build/verify the universal APK.
3. Install on a physical Android device.
4. Verify DNS response packets arrive back at the Android TUN.
5. Verify HTTPS data in both directions and non-zero byte counters.
6. Verify disconnect/reconnect and native file-descriptor cleanup.
7. Do not claim general UDP support until a matching remote UDP transport exists and is device-tested.

A successful CI build is not proof of real-world VPN traffic. Do not describe the VPN as fully internet-connected until the physical-device traffic checks pass.

# ETUZA TUNNEL PLUS — Native VPN engine status

## Active data path

`Android VpnService TUN` → `Hev SOCKS5 TUN (udp: 'tcp')` → `local custom SOCKS5 bridge` → `JSch SSH direct-tcpip` → `DNSTT raw TCP stream` → `DNSTT over DNS/UDP`.

- DNSTT outer transport remains DNS/UDP using the profile resolver (normally `8.8.8.8:53`).
- DNSTT's local raw TCP listener is `127.0.0.1:2222`; SSH authenticates through this local stream.
- Local SOCKS5 remains `127.0.0.1:10880` (or the configured profile port).
- Hev SOCKS5 TUN remains the only active TUN packet engine; `tun2proxy` is not used.
- Hev's FWD UDP extension (SOCKS command `0x05`) is handled by ETUZA's local SOCKS5 server. It is not forwarded to a remote service on port 17300.
- DNS UDP datagrams (destination port 53) are converted to length-prefixed DNS-over-TCP requests through SSH `direct-tcpip` to the resolver address in the FWD UDP frame.
- Non-DNS UDP is not transported over this TCP-only SSH path; it is dropped so applications can use TCP fallback where supported.
- TCP CONNECT continues through SSH `direct-tcpip`.
- The Android VPN app is excluded from its own VPN so the DNSTT outer DNS/UDP socket does not loop into TUN.

## FWD UDP framing

The local SOCKS5 bridge accepts Hev's proprietary FWD UDP request, replies success, then reads frames in the form:

`[payload length: 2 bytes][header length: 1 byte][SOCKS address][UDP payload]`.

For DNS, ETUZA opens an SSH direct-tcpip channel to `resolver:53`, sends the DNS-over-TCP two-byte length prefix and query, reads the length-prefixed response, and returns it in the matching Hev frame. No server shell, Python process, UDPGW, or extra remote relay port is required for DNS forwarding.

## Connection status and validation

- DNSTT, SSH, local SOCKS5 and Hev startup are transport-stage checks, not proof that application internet traffic works.
- Do not claim general UDP/QUIC/voice/game support on a TCP-only SSH profile.
- A successful CI build verifies compilation and packaging only.
- Physical-device tests must verify DNS queries and HTTPS in both directions, plus WhatsApp/Telegram message send and receive, reconnect, descriptor cleanup and mobile-network behavior before the build is described as fully working.

## Requested DNS concurrency tuning

The requested target values are 20 DNS query workers and a DNS work channel capacity of 50. These values are not currently exposed by the bundled Go mobile DNSTT client and must not be represented as active until implemented in the DNSTT transport and measured under load.

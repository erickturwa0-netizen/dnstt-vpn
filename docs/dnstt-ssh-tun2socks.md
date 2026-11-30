# DNSTT + SSH traffic path

The Android Flutter UI and its existing MethodChannel are preserved. For DNSTT + SSH mode, the native path is:

1. The Go mobile DNSTT client establishes its DNS tunnel and exposes the SSH endpoint on localhost port 7001.
2. JSch connects the configured SSH account through that DNSTT TCP endpoint.
3. The app exposes a local no-auth SOCKS5 listener on localhost port 7000.
4. Android VPNService captures device IPv4 and IPv6 traffic in its TUN descriptor.
5. The native Hev SOCKS5 TUN engine forwards TCP through SOCKS5 and sends UDP using its FWD_UDP-over-TCP extension.
6. The SSH SOCKS5 adapter forwards TCP with SSH direct-tcpip channels. DNS UDP is translated to DNS-over-TCP through an SSH direct-tcpip channel to the selected resolver on port 53.

The service only reports connected after a TCP/HTTP probe and a DNS query through the SSH FWD_UDP path succeed.

## Limits

This SSH transport carries TCP and DNS UDP encapsulated over TCP. It does not provide generic UDP relay through the SSH channel, so UDP-only applications, game traffic, and QUIC may fail or fall back to TCP. IPv6 egress is not assumed to be available on the SSH server; AAAA answers are returned as NODATA and IPv6 SOCKS CONNECT is rejected so clients can prefer IPv4.

## Local endpoints

- DNSTT-to-SSH TCP endpoint: 127.0.0.1:7001
- SSH SOCKS5 listener used by TUN engine: 127.0.0.1:7000
- DNS resolver: supplied by the user's server configuration; port 53 is used for DNS-over-TCP through SSH.

No SSH password or private key is stored in this repository. Credentials are passed at runtime.

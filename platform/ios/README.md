# ETUZA iOS Packet Tunnel bridge

This directory contains the Apple mobile bridge for iPhone (iOS) and iPad
iPadOS, using Network Extension APIs and the shared Rust packet engine.
The same iOS-family Packet Tunnel extension model is used on both devices;
the iPad does not use the macOS desktop `.dmg`.

## Components

- `packet-bridge/`: Rust static library exposing a C ABI for packet input,
  output, status and lifecycle.
- `PacketTunnelExtension/PacketTunnelProvider.swift`: Apple's
  `NEPacketTunnelProvider` implementation. It receives layer-3 packets using
  `NEPacketTunnelFlow.readPackets`, feeds the Rust engine, and sends packets
  back through `writePackets`.
- `PacketTunnelExtension/PacketTunnel.entitlements`: the Network Extension
  packet-tunnel entitlement.
- `PacketTunnelExtension/Info.plist`: Packet Tunnel extension registration.

## Connection lifecycle

The containing ETUZA app must start the DNSTT + SSH or Slipstream + SSH
transport first and make its local SOCKS5 endpoint available to the extension.
It then supplies these provider-configuration values:

- `transport_ready`: must be true only after the transport service has
  successfully started and the SOCKS5 endpoint is listening.
- `proxy_host`, `proxy_port`: that local SOCKS5 endpoint.
- `protocol`: `dnstt_ssh` or `slipstream_ssh`.
- `mtu`: interface MTU, 576..1500.

The provider fails closed when the transport readiness flag is missing or
false. Only after that guard does it install IPv4 and IPv6 default routes and
the configured DNS server. The Rust engine forwards TCP and IPv4 DNS/53 over
the local SOCKS5 endpoint. Other UDP is currently unsupported and is counted
as unsupported by the packet engine.

## Build and signing requirements

The Swift source must be added to a separate Xcode **Packet Tunnel Provider**
app-extension target. The extension needs its own bundle identifier, the
Network Extension capability, and the entitlement in
`PacketTunnel.entitlements`. The containing app must use
`NETunnelProviderManager` to configure and start the provider.

The containing app and Packet Tunnel extension are now defined in
`project.yml` and generated with XcodeGen. The host app includes an **Update
Servers** screen that reads enabled profiles from the same ETUZA website API
used by Android and desktop, then stores the complete profile credentials in
iOS Keychain. The Packet Tunnel extension links the Rust static bridge built
from `packet-bridge` and exposes `etuza_ios_packet_bridge.h` through its
bridging header.

The CI workflow builds the unsigned iOS Simulator app and extension. A signed
iPhone/iPad installation still requires an Apple Developer App ID,
provisioning profile and signing identity that include the Network Extension
entitlement. The Connect action is not exposed until the local DNSTT/SSH or
Slipstream/SSH transport service and SOCKS5 endpoint are ready and have passed
on-device tests.

Do not set `transport_ready=true` until the matching local DNSTT/SSH or
Slipstream/SSH service has been implemented, started, and checked. Do not
enable the provider UI until on-device packet forwarding and route cleanup
have been tested.

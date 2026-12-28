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

The Xcode project must link the Rust static library produced from
`packet-bridge` and expose `etuza_ios_packet_bridge.h` as a bridging header.
Apple provisioning profiles must include the Network Extension entitlement.
This repository currently has no Xcode project, Apple team provisioning
profile, or signing identity, so the source scaffold is not yet an installable
IPA for iPhone or iPad and is not a verified Apple mobile VPN.

Do not set `transport_ready=true` until the matching local DNSTT/SSH or
Slipstream/SSH service has been implemented, started, and checked. Do not
enable the provider UI until on-device packet forwarding and route cleanup
have been tested.

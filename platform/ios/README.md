# ETUZA Tunnel Plus — iOS and iPadOS

This directory builds the iPhone and iPad host application and its Apple
Network Extension Packet Tunnel provider. The iOS app manages server profiles;
the extension owns the tunnel data plane.

## Connection architecture

On a physical iPhone/iPad, the Packet Tunnel extension starts one of these
in-process transports:

- **DNSTT + SSH:** the embedded Go DNSTT client opens a loopback TCP listener;
  the shared Rust SSH adapter authenticates through it using a pinned SSH
  SHA-256 host-key fingerprint, then exposes a loopback SOCKS5 CONNECT service.
- **Slipstream + SSH:** the embedded Slipstream Rust/QUIC client opens the
  loopback TCP listener; the same SSH adapter validates the host key, logs in,
  and provides SOCKS5.

The Rust packet engine connects Apple's NEPacketTunnelFlow to that SOCKS5
endpoint. It currently forwards TCP and DNS over UDP/53 (converted to DNS over
TCP through SSH). Other UDP protocols are not forwarded yet. Do not interpret
the iOS VPN's "Connected" system status as proof that unsupported UDP traffic
works.

The underlay DNS resolver is kept as profile data and used by the DNSTT or
Slipstream transport. The device's DNS requests are routed through the virtual
interface and packet engine; desktop route setup separately keeps the
underlay resolver reachable through the physical network while selecting a
different system DNS resolver for traffic through the TUN.

## Profile storage and lifecycle

1. The containing app downloads enabled dnstt_ssh and slipstream_ssh
   profiles from the ETUZA website.
2. The complete profile, including SSH credentials and the verified host-key
   fingerprint, is stored in the shared iOS Keychain access group.
3. ETUZAVPNManager creates or updates a NETunnelProviderManager entry. Its
   provider configuration contains only the profile ID and MTU; it does not
   copy SSH passwords into Network Extension preferences.
4. Pressing CONNECT asks iOS to start the Packet Tunnel extension. The
   extension reads the selected profile from Keychain, starts the matching
   in-process underlay, verifies the SSH host key, authenticates, starts the
   SOCKS5 packet engine, then applies IPv4/IPv6 interface, route and DNS
   settings.
5. DISCONNECT stops the packet engine and underlay and clears the virtual
   interface settings. iOS restores the routes and DNS settings that preceded
   the VPN session.

A profile without a SHA256 SSH host-key fingerprint is rejected. The
fingerprint must be verified from the SSH server's actual host key and entered
in the ETUZA admin website; it must not be guessed.

## iOS project and CI

project.yml defines the host app and the PacketTunnelExtension app-extension
target. The extension uses com.apple.networkextension.packet-tunnel and
PacketTunnelProvider as its principal class. CI builds the Rust bridge for
physical iPhone/iPad ARM64 and Apple Silicon Simulator, builds the in-process
DNSTT archive for iPhone/iPad, then builds unsigned device and simulator
targets.

The iOS Simulator DNSTT stub intentionally refuses to start a tunnel; the
real Go DNSTT transport is built for physical iPhone/iPad ARM64. Simulator
compilation is not a substitute for a physical-device network test.

## Apple Developer provisioning required

Before signing or installing on a physical iPhone/iPad:

1. Create explicit App IDs matching both bundle identifiers:
   - com.etuza.tunnelplus.ios
   - com.etuza.tunnelplus.ios.PacketTunnel
2. Enable Apple's Network Extensions capability and the
   packet-tunnel-provider entitlement for the Packet Tunnel app-extension
   target and its containing app as required by the Apple Developer portal.
3. Enable the Keychain Sharing capability and assign the shared group
   $(AppIdentifierPrefix)com.etuza.tunnelplus.shared to both targets.
4. Regenerate provisioning profiles after changing App ID capabilities.
   The profiles must include the Network Extension and Keychain Sharing
   entitlements and use the same Apple Developer Team/App Identifier Prefix.
5. Sign both the containing app and Packet Tunnel extension with the matching
   distribution/development identity and provisioning profiles.

Apple requires the Network Extension entitlement to use NEPacketTunnelProvider
and NETunnelProviderManager; an unsigned CI build cannot prove that the
entitlement is authorized by the developer account. The project does not
contain a developer certificate or provisioning profile, and CI does not
publish a signed IPA.

## Real-device verification still required

The following checks cannot be certified by a simulator compile:

- Install the signed build on a real iPhone and iPad with the approved
  provisioning profiles.
- Confirm iOS Settings displays the ETUZA VPN configuration and requests the
  expected user approval.
- Test DNSTT + SSH and Slipstream + SSH independently against real servers
  whose SSH host-key fingerprints are verified.
- Confirm IPv4 and IPv6 TCP connectivity, DNS over the tunnel, DNS resolver
  bypass for the underlay, and clean route/DNS restoration after disconnect.
- Confirm cellular-to-Wi-Fi switching, sleep/wake, tunnel reassertion and
  repeated connect/disconnect cycles.
- Measure memory, CPU, battery and packet loss under sustained traffic.

Until those tests pass, this work is a development build, not a certified
production VPN release.

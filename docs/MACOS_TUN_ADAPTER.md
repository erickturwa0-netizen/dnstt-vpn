# ETUZA macOS utun adapter

The native macOS packet adapter lives in
`rust/etuza-tunnel-core/src/macos_tun.rs` and implements the shared
`PacketDevice` contract.

## Interface lifecycle

The adapter leaves the interface name unset so macOS can assign a valid
`utunN` name. It creates a layer-3 interface, applies the requested MTU and
brings its link up. It does not set an address, destination, netmask, DNS
resolver, gateway, policy rule or route.

The device name and MTU are reported to the desktop UI. Packet send and
receive accept complete IPv4 or IPv6 packets and reject invalid versions,
oversized frames and partial writes. Stopping the adapter drops the TUN
device handle.

Direct utun creation can be denied by macOS depending on process privileges
and Network Extension entitlements. This scaffold does not yet include the
production Network Extension host app, entitlement, installer approval flow
or signed/notarized distribution.

## Build validation

The macOS workflow runs on a macOS 15 GitHub Actions runner, runs the shared
core tests on the native host and cross-checks the Intel target. It builds
Tauri's `universal-apple-darwin` target, which combines:
- `aarch64-apple-darwin`
- `x86_64-apple-darwin`

The CI `.dmg` is an unsigned validation artifact, not a public release.

## Not a complete VPN yet

The adapter only proves that a native packet interface can be opened and
closed. A functional ETUZA connection still needs the DNSTT + SSH or
Slipstream + SSH transport service, secure credential handling, local SOCKS5
readiness checks, packet-engine wiring, DNS policy, safe route installation
and rollback, reconnect handling and actual traffic tests.

Only `dnstt_ssh` and `slipstream_ssh` remain supported. The shared packet
engine is TCP-focused and intercepts IPv4 DNS/53 for DNS-over-TCP. Other UDP
is unsupported.

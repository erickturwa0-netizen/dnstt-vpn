# ETUZA Linux packet adapter

The Linux TUN adapter lives in `rust/etuza-tunnel-core/src/linux_tun.rs` and
implements the shared `PacketDevice` contract.

It creates an ephemeral layer-3 TUN interface (default name `etuza0`), sets
the configured MTU and brings the interface link up. It does not assign
addresses, DNS resolvers, gateways, policy rules or routes. Linux normally
requires root privileges or `CAP_NET_ADMIN` to create a TUN device.

Packet reads use a zero-duration receive poll so the shared packet engine can
check for shutdown without blocking. Packet writes require a complete IPv4 or
IPv6 packet and reject oversized or partial writes. Dropping the non-persistent
device closes its descriptor; the kernel removes the interface.

The `.etuza` profile remains platform-neutral. Linux still needs its own
desktop frontend, website-profile client, secure credential storage and a
transport service that starts DNSTT + SSH or Slipstream + SSH and supplies
the local SOCKS5 endpoint. Do not install routes or enable Connect before that
transport, route rollback and end-to-end traffic tests are complete.

## CI targets

The Linux adapter workflow checks x86, x64, ARMv7 and ARM64. x64 runs unit
tests on the Linux runner; cross targets run Rust compile checks. Runtime TUN
creation still needs a Linux host with the required TUN module and permissions.

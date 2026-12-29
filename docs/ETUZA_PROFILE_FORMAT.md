# ETUZA custom profile format

The .etuza file is a UTF-8 JSON document with a versioned envelope. The same
file format is intended for Android, iOS, Windows and Linux clients; each OS
still supplies its own VPN/TUN adapter.

## Version 1

Required top-level fields are format (etuza), version (1) and profile.
The profile contains the name, protocol, tunnel domain/public key, UDP DNS
resolver, SSH endpoint, optional Slipstream settings and network MTU.

Supported protocol identifiers in version 1 are:

- dnstt_ssh
- slipstream_ssh

Other protocols are rejected rather than silently treated as a supported mode.
Only UDP DNS resolvers on port 53 are accepted by the current app integration.

## Example

A minimal file contains a profile object with name, protocol, tunnel, resolver,
and ssh. The sample files in examples/ provide complete DNSTT and Slipstream
documents.

Slipstream defaults to a 5000 ms keep-alive, auto congestion control, GSO
disabled, and SSH connection method. network.mtu defaults to 1400.

## Credentials and safety

SSH and Slipstream SOCKS passwords are runtime-only values. Importers may accept
them when present, but ETUZA serialization always omits them. Users must enter
the password again on each device, where it is stored using that platform's
secure storage. Do not place passwords, access codes, tokens or private keys in
a profile intended to be shared.

The format does not grant server access or bypass the ETUZA website's server
enable/access-code policy. It only transports the public connection settings.

## Platform implementation status

The shared Rust core validates the versioned profile. The Android Flutter app
can import and export .etuza files. The Windows desktop shell can import,
validate, store and re-export a clean profile file. iOS and Linux still require
their native app packaging and VPN/TUN adapters before they can connect.

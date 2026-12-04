# ETUZA native tunnel engine integration notes

Status: investigation / porting preparation only. This branch is not yet a working engine and must not be released as an APK.

## Pinned upstream source

- Repository: https://github.com/dnstt-xyz/dnstt_xyz_app
- Revision: 8155cde0353433646aceacca1414913fc9a304a7
- Main repository license: CC0-1.0
- Slipstream submodule: https://github.com/Mygod/slipstream-rust
- Slipstream revision: bc772dd07d9a136dbd7553b0da575526de207847
- Slipstream license: Apache-2.0

## ETUZA v575 findings

The current ETUZA `DnsttVpnService.kt` only establishes a TUN interface and emits status events. It does not start a DNSTT client, authenticate SSH, read packets from the TUN file descriptor, or forward application traffic. A Connected status from this implementation is therefore not proof of working internet traffic.

The Flutter contract currently uses:
- Method channel: `com.dnstt.vpn/engine`
- Event channel: `vpn_status`
- Start extras: `pubkey`, `domain`, `nameserver`, `ssh_user`, `ssh_pass`, `dnstt_local`, `socks_local`, `mtu`, `transport`
- Existing status events include `dnstt_started`, `ssh_connected`, `tunnel_started`, `tunnel_failed`, `ssh_failed`, `disconnected`

## Upstream engine components

The pinned upstream implementation contains:
- Go gomobile DNSTT client exposed as `mobile.Mobile.newClient(...)`
- Kotlin VPN packet loop with IPv4/TCP/UDP processing
- SOCKS5 client and TCP connection state machine
- Rust Slipstream client launched as an Android subprocess named `libslipstream_client.so`
- SSH client based on JSch

Slipstream is a subprocess, not a JNI library. DNSTT uses the generated gomobile AAR.

## Integration blockers that must be resolved before activation

1. Port the upstream VPN packet loop and its packet/header helper classes into ETUZA's `com.dnstt.vpn` package, preserving the existing Flutter channels and status event contract.
2. Build the Go gomobile AAR for both Android ARM ABIs and add it to Gradle dependencies.
3. Build the pinned Slipstream submodule for `armeabi-v7a` and `arm64-v8a`; verify the produced executable filename and runtime extraction permissions.
4. The upstream SSH helper hard-codes local forwarding ports. Verify the DNSTT local SOCKS endpoint and SSH target mapping before reuse; do not assume ETUZA's current `127.0.0.1:2222` and `127.0.0.1:1080` extras match it.
5. The upstream VPN service's SSH mode assumes a SOCKS proxy already exists. ETUZA must explicitly orchestrate DNSTT/Slipstream -> SSH -> final SOCKS proxy and verify each hop.
6. Confirm the website profile schema supplies the actual SSH host/port and protocol-specific values needed by the engine. Do not treat SSH username/password alone as a complete server endpoint.
7. Add packet-level and end-to-end traffic tests. A successful TUN establish or local SOCKS listener is insufficient; verify a real HTTPS request through the tunnel and test DNS, WhatsApp, and Telegram traffic on a device.

## Release gate

Do not merge or publish until:
- Both ARM ABIs build and package correctly.
- DNSTT and Slipstream each pass a real proxied HTTPS connectivity check.
- SSH chaining is authenticated and tested independently over both transports.
- Disconnect reliably closes the TUN, native client, SSH session, sockets, and subprocess.
- Existing ETUZA signing key and updater compatibility are preserved.
- No Hev / hevTun2Socks dependency is introduced.


## Follow-up audit (2026-12-04)

Additional files inspected:
- ETUZA `MainActivity.kt`, `Server` model and `VpnService` Dart bridge.
- Upstream `DnsttVpnService.kt`, `SlipstreamBridge.kt`, `Socks5Client.kt`, `AndroidManifest.xml`, and Go `mobile/mobile.go`.

Confirmed details:
- ETUZA's existing MethodChannel/EventChannel can be preserved; the current Android bridge sends the profile values as intent extras to the service.
- ETUZA's `Server` model currently has no separate SSH host or SSH port. It has only the tunnel domain, resolver, public key, and SSH credentials. This means a distinct SSH endpoint cannot be selected from the current profile data without a schema change.
- The upstream Go DNSTT client supports a socket-protection callback. It must call Android `VpnService.protect(fd)` for the DNS UDP socket to prevent recursive routing into the TUN.
- The upstream Slipstream bridge starts `libslipstream_client.so` using ProcessBuilder. Its current resolver argument construction adds `:53`, so ETUZA must normalize resolver values that may already include a port.
- The upstream VPN service expects a SOCKS endpoint for packet forwarding. SSH mode is not itself an SSH login implementation; SSH session startup and readiness must be completed separately before the VPN data plane is marked connected.

Current status remains preparation/audit. No native engine source has yet been ported, no Go AAR or Rust binaries have been built, and no new APK has been generated.


## SSH helper inspection

The pinned upstream tree also contains `SshTunnelClient.kt` (JSch). Its documented topology is DNSTT local forward -> SSH session -> local SOCKS5 listener. The helper connects its SSH session to `127.0.0.1:7001` and opens the local SOCKS5 proxy on port `1080`. This indicates that the SSH server is expected to be reachable through a local port exposed by the DNSTT proxy service; it is not simply an external SSH host field.

Important integration checks before reusing this helper:
- Verify which upstream proxy service binds local port 7001 and how it forwards to the SSH server's port 22.
- Do not point the SSH helper at the DNSTT SOCKS listener by assumption; the port 7001 hop is a separate local forwarding endpoint.
- The current ETUZA extras use `127.0.0.1:2222` and `127.0.0.1:1080`, which differ from upstream's hard-coded SSH hop (7001). Replace hard-coded values with explicit configuration only after the actual port-forward topology is confirmed.
- The helper implements a local SOCKS5 server itself. Avoid starting a second SOCKS listener on the same port.
- The helper's current SOCKS request parsing uses single reads for protocol messages; production integration should use exact-length reads to handle fragmented TCP input safely.

Therefore a distinct public SSH host field is not necessarily required if ETUZA's DNSTT endpoint already forwards the SSH server to a local port. The required missing piece is to verify and configure the local forwarding hop and remote SSH port in the selected server profile/backend.


## DNS transport selection requirement

ETUZA's normal DNSTT profile must default to DNS over UDP (`udp`). The Flutter server model now reads the website's `dnsTransport` field first (falling back to legacy `transport`, then `udp`), preserves it in profile serialization/copy operations, and the VPN provider passes the selected value into the Android MethodChannel start arguments. The Android bridge already defaults a missing transport extra to `udp`.

Important: passing a transport label through the UI/bridge does not by itself make the native client support TCP, DoT, or DoH. The pinned Go DNSTT client uses DNS UDP sockets; alternate DNS transports must not be advertised as working until a compatible resolver/transport adapter is implemented and tested. Keep UDP as the active default for DNSTT and verify that the native Go socket uses UDP and is protected with `VpnService.protect(fd)`.


## Smart DNS across all profiles (requested)

Product requirement: provide a global Smart DNS mode that applies to every server profile, not a per-profile-only toggle. Smart mode should:
- Default to enabled, with a Manual DNS override available to the user.
- Probe a maintained list of approved public DNS resolvers and select a reachable, responsive resolver; do not assume a resolver is healthy based only on a successful ping.
- Re-check resolver health when the network changes and when DNS queries fail, then fail over to another healthy resolver with bounded retries and backoff.
- Keep the selected resolver and its supported transport visible in the profile/status UI; preserve a user-pinned resolver in Manual mode.
- Use DNS-over-UDP as the default transport for DNSTT. Do not silently label TCP, DoT, or DoH as supported until the native engine has a tested adapter for each.
- Avoid hard-coding one global resolver into every server profile. The global Smart DNS policy should choose a resolver at connection time and pass the resolved address/port and transport into the native engine.
- Ensure the DNS socket is protected with Android VpnService.protect(fd) to prevent recursive routing through the VPN TUN.
- Test resolver selection, failover, captive/blocked DNS networks, IPv4/IPv6 behavior, and real DNS lookups over both DNSTT and Slipstream before release.

This section records the requested behavior only; Smart DNS selection/failover is not yet implemented in the APK.

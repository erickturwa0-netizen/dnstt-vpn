# ETUZA Engine Catalog

This Android library packages the engine registry into the **single ETUZA TUNNEL PLUS APK**. Engine implementations are downloaded on demand as signed native-library archives; users do not install separate engine APKs.

- `src/main/assets/engines.json`: engine registry and implementation status.
- `src/main/assets/transports.json`: transport/security capability registry.
- DNSTT, Slipstream and the Xray-core runtime are supported downloadable modules for ARMv7, ARM64 and x86_64.
- Xray's gomobile core runs in the dedicated Android process `:xray_engine` so its `libgojni.so` does not conflict with DNSTT's Go runtime. The Engine Manager downloads and verifies the Xray library and its signed `geoip.dat` / `geosite.dat` assets on demand.
- The Xray module exposes an AIDL start API accepting a complete Xray JSON configuration and the app's VPN TUN file descriptor. The existing profile editor/connection screen must supply that configuration before Xray can be used as a complete user-facing tunnel mode.
- Other catalog entries remain planned or need an upstream source/specification; they are not represented as working downloadable engines.

SNI, TLS, ALPN, WebSocket, HTTP, gRPC, REALITY, XTLS Vision and fragmentation are transport/security features, not standalone tunnel engines. Valid feature combinations must be enforced by each engine adapter.

Licences for the Android Xray binding and Xray-core are retained under `licenses/`.

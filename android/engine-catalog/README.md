# ETUZA Engine Catalog

This Android library packages the engine registry into the **single ETUZA TUNNEL PLUS APK**. Engine implementations are downloaded on demand as signed native-library archives; users do not install separate engine APKs.

- `src/main/assets/engines.json`: engine registry and implementation status.
- `src/main/assets/transports.json`: transport/security capability registry.
- The in-app Engine Manager shows all catalog entries, but exposes Download only when a native implementation and service adapter are actually included in the app build.
- At this revision, DNSTT and Slipstream are the only supported on-demand native modules. The remaining entries are catalog records, not working downloadable engines yet.

SNI, TLS, ALPN, WebSocket, HTTP, gRPC, REALITY, XTLS Vision and fragmentation are transport/security features, not standalone tunnel engines. Valid feature combinations must be enforced by each engine adapter.

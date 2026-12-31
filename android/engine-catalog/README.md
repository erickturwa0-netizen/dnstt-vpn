# ETUZA Engine Catalog

This lightweight Android library carries the versioned registry for every requested protocol engine and transport/security option. It does not claim that a placeholder is a working engine: each descriptor has an explicit status. DNSTT and Slipstream are the only separately packaged engine APKs currently wired to native implementations. Other modules must be backed by a verified upstream implementation, supported ABI builds, service adapter, integration tests, and signing before being marked available.

- `src/main/assets/engines.json`: engine registry and module identifiers.
- `src/main/assets/transports.json`: transport/security capability registry.

SNI, TLS, ALPN, WebSocket, HTTP, gRPC, REALITY, XTLS Vision, and fragmentation are transport/security features, not standalone tunnel engines. The app must validate feature combinations against each engine's capabilities.

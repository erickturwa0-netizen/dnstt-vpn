# Third-party notices

## Slipstream Rust client

ETUZA TUNNEL PLUS bundles the `slipstream-client` command-line client from [Mygod/slipstream-rust](https://github.com/Mygod/slipstream-rust), licensed under Apache License 2.0. The source is built in CI for Android ARMv7 and ARM64. See the upstream repository's `LICENSE` file for the full license text.

## Xray-core

ETUZA TUNNEL PLUS includes Xray-core through [2dust/AndroidLibXrayLite](https://github.com/2dust/AndroidLibXrayLite), pinned to commit `2588aa7d8eb8879a05ba98f263d13faf4facdaf1`. Xray-core is licensed under the Mozilla Public License 2.0. See `licenses/Xray-core-LICENSE.txt`.

## AndroidLibXrayLite

The Android Go binding used to embed Xray-core is licensed under GNU Lesser General Public License 3.0. Its upstream source is available at [2dust/AndroidLibXrayLite](https://github.com/2dust/AndroidLibXrayLite). The combined Android AAR is built from the DNSTT module and the pinned Xray binding source during CI. See `licenses/AndroidLibXrayLite-LICENSE.txt`.

The Xray binding is kept in a separate Go source file under `scripts/xray_mobile_bridge.go`; it is copied into the temporary upstream DNSTT Go module only during the reproducible CI build.

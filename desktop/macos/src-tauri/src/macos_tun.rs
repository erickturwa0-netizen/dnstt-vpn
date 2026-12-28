//! App-side macOS utun packet adapter state.
//!
//! The actual packet-device implementation is shared with the platform core.
//! This module is intentionally small and keeps the Tauri app's dependency on
//! the shared implementation explicit.

pub use etuza_tunnel_core::macos_tun::{MacOsTunDevice, MacOsTunStatus};

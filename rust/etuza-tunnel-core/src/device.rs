//! Common packet-device contract for native platform TUN adapters.
//!
//! This interface moves only Layer-3 IPv4/IPv6 packets. It does not configure
//! routes, DNS, interface addresses or system proxy settings; those are
//! platform-specific operations coordinated by the app's connection manager.

/// Minimal synchronous packet interface shared by native Windows, Linux and
/// macOS adapters, with an equivalent bridge contract for iOS. Blocking
/// receives should be performed on a dedicated worker thread, never on the UI
/// thread.
pub trait PacketDevice: Send + Sync {
    /// Write one complete IPv4 or IPv6 packet into the operating-system TUN.
    fn send_packet(&self, packet: &[u8]) -> Result<(), String>;

    /// Receive the next packet, returning an empty option when no packet is queued.
    fn try_receive_packet(&self) -> Result<Option<Vec<u8>>, String>;

    /// Stop packet I/O and release the active session.
    fn shutdown(&self) -> Result<(), String>;
}

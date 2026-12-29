//! Windows layer-3 packet device backed by the official signed Wintun DLL.
//!
//! This module owns the Windows TUN adapter/session only. It deliberately does
//! not add addresses, routes, DNS settings or a default gateway yet; those must
//! be installed atomically with the complete tunnel data plane so that a
//! partially configured adapter cannot interrupt the host's normal network.

use std::path::Path;
use std::sync::Arc;

use wintun::{Adapter, Session, Wintun};

const ADAPTER_NAME: &str = "ETUZA Tunnel Plus";
const ADAPTER_TYPE: &str = "ETUZA";
const RING_CAPACITY: u32 = 0x4_0000; // 256 KiB, power of two and above Wintun minimum.

pub struct WindowsTunDevice {
    // Rust drops fields in declaration order. Keep the DLL last so the
    // session and adapter are destroyed before the dynamically loaded code.
    session: Arc<Session>,
    adapter: Arc<Adapter>,
    _wintun: Wintun,
    mtu: u16,
    adapter_index: u32,
    driver_version: String,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct WindowsTunStatus {
    pub adapter_name: String,
    pub adapter_index: u32,
    pub mtu: u16,
    pub driver_version: String,
    pub session_ready: bool,
    /// Packet forwarding, routes and tunnel protocol are not enabled here.
    pub tunnel_engine_ready: bool,
}

impl WindowsTunDevice {
    /// Opens the ETUZA adapter or creates it from the official Wintun DLL.
    /// Creating a virtual network adapter normally requires Administrator
    /// privileges. No host routes or addresses are changed by this function.
    pub fn open_or_create(dll_path: &Path, mtu: u16) -> Result<Self, String> {
        if !(576..=1500).contains(&mtu) {
            return Err("MTU must be between 576 and 1500.".to_owned());
        }
        if !dll_path.is_file() {
            return Err(format!(
                "Official Wintun DLL was not found at {}. Reinstall ETUZA Tunnel Plus.",
                dll_path.display()
            ));
        }

        // The file is bundled from the official Wintun 0.14.1 signed release
        // and SHA-256 checked in CI before it enters the installer.
        let wintun = unsafe { wintun::load_from_path(dll_path) }
            .map_err(|error| format!("Could not load the signed Wintun library: {error}"))?;

        let adapter = match Adapter::open(&wintun, ADAPTER_NAME) {
            Ok(adapter) => adapter,
            Err(_) => Adapter::create(&wintun, ADAPTER_NAME, ADAPTER_TYPE, None)
                .map_err(|error| {
                    format!(
                        "Could not create the Wintun adapter. Run ETUZA Tunnel Plus as Administrator and try again: {error}"
                    )
                })?,
        };

        adapter
            .set_mtu(mtu as usize)
            .map_err(|error| format!("Could not configure Wintun MTU: {error}"))?;

        let adapter_index = adapter
            .get_adapter_index()
            .map_err(|error| format!("Could not read Wintun adapter index: {error}"))?;

        let driver_version = wintun::get_running_driver_version(&wintun)
            .map(|version| version.to_string())
            .unwrap_or_else(|_| "installed".to_owned());

        let session = Arc::new(
            adapter
                .start_session(RING_CAPACITY)
                .map_err(|error| format!("Could not start Wintun packet session: {error}"))?,
        );

        Ok(Self {
            _wintun: wintun,
            adapter,
            session,
            mtu,
            adapter_index,
            driver_version,
        })
    }

    pub fn status(&self) -> WindowsTunStatus {
        WindowsTunStatus {
            adapter_name: self.adapter.get_name().unwrap_or_else(|_| ADAPTER_NAME.to_owned()),
            adapter_index: self.adapter_index,
            mtu: self.mtu,
            driver_version: self.driver_version.clone(),
            session_ready: true,
            tunnel_engine_ready: false,
        }
    }

    /// Reads one packet from the Wintun receive ring without blocking.
    /// The future Windows packet engine will poll this method from its worker.
    pub fn try_receive_packet(&self) -> Result<Option<Vec<u8>>, String> {
        self.session
            .try_receive()
            .map(|packet| packet.map(|packet| packet.bytes().to_vec()))
            .map_err(|error| format!("Wintun packet receive failed: {error}"))
    }

    /// Writes one complete IPv4/IPv6 packet to the Wintun interface.
    pub fn send_packet(&self, bytes: &[u8]) -> Result<(), String> {
        if bytes.is_empty() || bytes.len() > self.mtu as usize || bytes.len() > u16::MAX as usize {
            return Err("IP packet length is outside the configured Wintun MTU.".to_owned());
        }
        match bytes[0] >> 4 {
            4 | 6 => {}
            _ => return Err("Wintun accepts complete IPv4 or IPv6 layer-3 packets only.".to_owned()),
        }
        let mut packet = self
            .session
            .allocate_send_packet(bytes.len() as u16)
            .map_err(|error| format!("Could not allocate Wintun send packet: {error}"))?;
        packet.bytes_mut().copy_from_slice(bytes);
        self.session.send_packet(packet);
        Ok(())
    }

    pub fn shutdown(&self) -> Result<(), String> {
        self.session
            .shutdown()
            .map_err(|error| format!("Could not stop Wintun packet session: {error}"))
    }
}

impl etuza_tunnel_core::device::PacketDevice for WindowsTunDevice {
    fn send_packet(&self, packet: &[u8]) -> Result<(), String> {
        WindowsTunDevice::send_packet(self, packet)
    }

    fn try_receive_packet(&self) -> Result<Option<Vec<u8>>, String> {
        WindowsTunDevice::try_receive_packet(self)
    }

    fn shutdown(&self) -> Result<(), String> {
        WindowsTunDevice::shutdown(self)
    }
}

//! macOS Layer-3 utun adapter implementing the shared PacketDevice contract.
//!
//! The OS chooses the utun interface name. This adapter creates the virtual
//! interface and sets its MTU/link state, but deliberately does not assign
//! addresses, install DNS settings, gateways, policy rules or routes.
//! The system may deny direct utun creation depending on the app's privileges
//! and Network Extension entitlements.

use std::sync::Mutex;
use std::time::Duration;

use tun::AbstractDevice;

const RECEIVE_POLL: Duration = Duration::ZERO;

pub struct MacOsTunDevice {
    device: Mutex<Option<tun::Device>>,
    name: String,
    mtu: u16,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct MacOsTunStatus {
    pub interface_name: String,
    pub mtu: u16,
    pub session_ready: bool,
    /// The shared packet engine and routing policy are separate concerns.
    pub tunnel_engine_ready: bool,
}

impl MacOsTunDevice {
    /// Create an L3 utun interface without assigning an address or adding routes.
    pub fn open(mtu: u16) -> Result<Self, String> {
        if !(576..=1500).contains(&mtu) {
            return Err("MTU must be between 576 and 1500.".to_owned());
        }

        // Leave the interface name unset so macOS can allocate a valid utunN.
        let mut config = tun::Configuration::default();
        config.mtu(mtu).layer(tun::Layer::L3).up();

        let device = tun::create(&config).map_err(|error| {
            format!(
                "Could not create a macOS utun interface. macOS may require an                  approved Network Extension or elevated permission for this                  operation: {error}"
            )
        })?;

        let actual_name = device
            .tun_name()
            .map_err(|error| format!("Could not read macOS utun interface name: {error}"))?;

        Ok(Self {
            device: Mutex::new(Some(device)),
            name: actual_name,
            mtu,
        })
    }

    pub fn status(&self) -> MacOsTunStatus {
        MacOsTunStatus {
            interface_name: self.name.clone(),
            mtu: self.mtu,
            session_ready: self.device.lock().map(|device| device.is_some()).unwrap_or(false),
            tunnel_engine_ready: false,
        }
    }
}

impl crate::device::PacketDevice for MacOsTunDevice {
    fn send_packet(&self, packet: &[u8]) -> Result<(), String> {
        if packet.is_empty() || packet.len() > usize::from(self.mtu) || packet.len() > u16::MAX as usize {
            return Err("IP packet length is outside the configured macOS utun MTU.".to_owned());
        }
        match packet[0] >> 4 {
            4 | 6 => {}
            _ => return Err("macOS utun accepts complete IPv4 or IPv6 layer-3 packets only.".to_owned()),
        }

        let guard = self.device.lock().map_err(|_| "macOS utun device lock is unavailable.".to_owned())?;
        let device = guard.as_ref().ok_or_else(|| "macOS utun device is stopped.".to_owned())?;
        let written = device
            .send(packet)
            .map_err(|error| format!("macOS utun packet write failed: {error}"))?;
        if written != packet.len() {
            return Err(format!("macOS utun packet write was partial ({written}/{} bytes).", packet.len()));
        }
        Ok(())
    }

    fn try_receive_packet(&self) -> Result<Option<Vec<u8>>, String> {
        let guard = self.device.lock().map_err(|_| "macOS utun device lock is unavailable.".to_owned())?;
        let device = guard.as_ref().ok_or_else(|| "macOS utun device is stopped.".to_owned())?;

        let mut buffer = vec![0u8; usize::from(self.mtu).max(1500)];
        match device.recv_timeout(&mut buffer, RECEIVE_POLL) {
            Ok(0) => Ok(None),
            Ok(length) => {
                buffer.truncate(length);
                match buffer.first().copied().unwrap_or_default() >> 4 {
                    4 | 6 => Ok(Some(buffer)),
                    _ => Err("macOS utun returned a non-IPv4/IPv6 packet.".to_owned()),
                }
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::TimedOut
                    || error.kind() == std::io::ErrorKind::WouldBlock =>
            {
                Ok(None)
            }
            Err(error) => Err(format!("macOS utun packet read failed: {error}")),
        }
    }

    fn shutdown(&self) -> Result<(), String> {
        let mut guard = self.device.lock().map_err(|_| "macOS utun device lock is unavailable.".to_owned())?;
        guard.take();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_invalid_mtu_before_opening_device() {
        assert!(MacOsTunDevice::open(575).is_err());
        assert!(MacOsTunDevice::open(1501).is_err());
    }
}

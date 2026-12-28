//! Linux layer-3 TUN adapter implementing the shared PacketDevice contract.
//!
//! This adapter creates an ephemeral TUN interface and brings its link up,
//! but deliberately does not assign IP addresses, install DNS settings,
//! gateways, policy rules or routes. Creating a TUN interface normally
//! requires root or CAP_NET_ADMIN. Dropping the device closes its file
//! descriptor and removes the non-persistent interface.

use std::sync::Mutex;
use std::time::Duration;

use tun::AbstractDevice;

const RECEIVE_POLL: Duration = Duration::ZERO;
const MAX_INTERFACE_NAME: usize = 15;

pub struct LinuxTunDevice {
    device: Mutex<Option<tun::Device>>,
    name: String,
    mtu: u16,
    interface_index: u32,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct LinuxTunStatus {
    pub interface_name: String,
    pub interface_index: u32,
    pub mtu: u16,
    pub session_ready: bool,
    /// The shared packet engine and routing policy are separate concerns.
    pub tunnel_engine_ready: bool,
}

impl LinuxTunDevice {
    /// Create an L3 TUN interface without assigning an address or adding routes.
    pub fn open(name: &str, mtu: u16) -> Result<Self, String> {
        validate_interface_name(name)?;
        if !(576..=1500).contains(&mtu) {
            return Err("MTU must be between 576 and 1500.".to_owned());
        }

        let mut config = tun::Configuration::default();
        config
            .tun_name(name)
            .mtu(mtu)
            .layer(tun::Layer::L3)
            .up();

        let device = tun::create(&config).map_err(|error| {
            let detail = error.to_string();
            let lower = detail.to_ascii_lowercase();
            if lower.contains("permission denied") || lower.contains("operation not permitted") {
                format!(
                    "Could not create the Linux TUN interface. Run ETUZA with root privileges or CAP_NET_ADMIN: {detail}"
                )
            } else {
                format!("Could not create Linux TUN interface {name}: {detail}")
            }
        })?;

        let actual_name = device
            .tun_name()
            .map_err(|error| format!("Could not read Linux TUN interface name: {error}"))?;
        let interface_index = device
            .tun_index()
            .map_err(|error| format!("Could not read Linux TUN interface index: {error}"))?
            as u32;

        Ok(Self {
            device: Mutex::new(Some(device)),
            name: actual_name,
            mtu,
            interface_index,
        })
    }

    pub fn status(&self) -> LinuxTunStatus {
        LinuxTunStatus {
            interface_name: self.name.clone(),
            interface_index: self.interface_index,
            mtu: self.mtu,
            session_ready: self.device.lock().map(|device| device.is_some()).unwrap_or(false),
            tunnel_engine_ready: false,
        }
    }
}

impl crate::device::PacketDevice for LinuxTunDevice {
    fn send_packet(&self, packet: &[u8]) -> Result<(), String> {
        if packet.is_empty() || packet.len() > usize::from(self.mtu) || packet.len() > u16::MAX as usize {
            return Err("IP packet length is outside the configured Linux TUN MTU.".to_owned());
        }
        match packet[0] >> 4 {
            4 | 6 => {}
            _ => return Err("Linux TUN accepts complete IPv4 or IPv6 layer-3 packets only.".to_owned()),
        }

        let guard = self.device.lock().map_err(|_| "Linux TUN device lock is unavailable.".to_owned())?;
        let device = guard.as_ref().ok_or_else(|| "Linux TUN device is stopped.".to_owned())?;
        let written = device
            .send(packet)
            .map_err(|error| format!("Linux TUN packet write failed: {error}"))?;
        if written != packet.len() {
            return Err(format!("Linux TUN packet write was partial ({written}/{} bytes).", packet.len()));
        }
        Ok(())
    }

    fn try_receive_packet(&self) -> Result<Option<Vec<u8>>, String> {
        let guard = self.device.lock().map_err(|_| "Linux TUN device lock is unavailable.".to_owned())?;
        let device = guard.as_ref().ok_or_else(|| "Linux TUN device is stopped.".to_owned())?;

        let mut buffer = vec![0u8; usize::from(self.mtu).max(1500)];
        match device.recv_timeout(&mut buffer, RECEIVE_POLL) {
            Ok(0) => Ok(None),
            Ok(length) => {
                buffer.truncate(length);
                match buffer.first().copied().unwrap_or_default() >> 4 {
                    4 | 6 => Ok(Some(buffer)),
                    _ => Err("Linux TUN returned a non-IPv4/IPv6 frame.".to_owned()),
                }
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::TimedOut
                    || error.kind() == std::io::ErrorKind::WouldBlock =>
            {
                Ok(None)
            }
            Err(error) => Err(format!("Linux TUN packet read failed: {error}")),
        }
    }

    fn shutdown(&self) -> Result<(), String> {
        let mut guard = self.device.lock().map_err(|_| "Linux TUN device lock is unavailable.".to_owned())?;
        if guard.take().is_some() {
            Ok(())
        } else {
            Ok(())
        }
    }
}

fn validate_interface_name(name: &str) -> Result<(), String> {
    if name.is_empty()
        || name.len() > MAX_INTERFACE_NAME
        || name == "."
        || name == ".."
        || !name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-' || byte == b'.')
    {
        return Err("Linux TUN interface name must be 1 to 15 safe ASCII characters.".to_owned());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_linux_interface_names() {
        assert!(validate_interface_name("etuza0").is_ok());
        assert!(validate_interface_name("etuza-tun").is_ok());
        assert!(validate_interface_name("").is_err());
        assert!(validate_interface_name("name with spaces").is_err());
        assert!(validate_interface_name("interface-name-too-long").is_err());
    }

    #[test]
    fn rejects_invalid_mtu_before_opening_device() {
        assert!(LinuxTunDevice::open("etuza-test", 575).is_err());
        assert!(LinuxTunDevice::open("etuza-test", 1501).is_err());
    }
}

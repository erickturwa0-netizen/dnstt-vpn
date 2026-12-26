//! Portable IP packet inspection helpers shared by desktop and mobile adapters.

/// Return the destination port when `packet` contains a complete, unfragmented
/// IPv4 or IPv6 UDP datagram. Malformed, truncated, fragmented and unsupported
/// packets return `None`.
pub fn udp_destination_port(packet: &[u8]) -> Option<u16> {
    match packet.first().copied()? >> 4 {
        4 => ipv4_udp_destination_port(packet),
        6 => ipv6_udp_destination_port(packet),
        _ => None,
    }
}

fn ipv4_udp_destination_port(packet: &[u8]) -> Option<u16> {
    if packet.len() < 20 || packet[9] != 17 {
        return None;
    }
    let header_len = ((packet[0] & 0x0f) as usize).checked_mul(4)?;
    if header_len < 20 || header_len.checked_add(8)? > packet.len() {
        return None;
    }
    let total_len = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    if total_len < header_len + 8 || total_len > packet.len() {
        return None;
    }
    // Reject fragmented datagrams; their UDP header or payload may be incomplete.
    let fragment = u16::from_be_bytes([packet[6], packet[7]]);
    if fragment & 0x3fff != 0 {
        return None;
    }
    let udp_len = u16::from_be_bytes([packet[header_len + 4], packet[header_len + 5]]) as usize;
    if udp_len < 8 || header_len.checked_add(udp_len)? > total_len {
        return None;
    }
    Some(u16::from_be_bytes([packet[header_len + 2], packet[header_len + 3]]))
}

fn ipv6_udp_destination_port(packet: &[u8]) -> Option<u16> {
    if packet.len() < 40 {
        return None;
    }
    let payload_len = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    if payload_len == 0 {
        // IPv6 jumbograms need a separate Hop-by-Hop Jumbo Payload option parser.
        return None;
    }
    let packet_end = 40usize.checked_add(payload_len)?;
    if packet_end > packet.len() {
        return None;
    }

    let mut next_header = packet[6];
    let mut offset = 40usize;
    for _ in 0..8 {
        match next_header {
            17 => {
                if offset.checked_add(8)? > packet_end {
                    return None;
                }
                let udp_len = u16::from_be_bytes([packet[offset + 4], packet[offset + 5]]) as usize;
                if udp_len < 8 || offset.checked_add(udp_len)? > packet_end {
                    return None;
                }
                return Some(u16::from_be_bytes([packet[offset + 2], packet[offset + 3]]));
            }
            // Hop-by-Hop, Routing, Destination Options, Mobility, HIP, Shim6.
            0 | 43 | 60 | 135 | 139 | 140 => {
                if offset.checked_add(2)? > packet_end {
                    return None;
                }
                let length = (packet[offset + 1] as usize + 1).checked_mul(8)?;
                if length < 8 || offset.checked_add(length)? > packet_end {
                    return None;
                }
                next_header = packet[offset];
                offset += length;
            }
            44 => {
                if offset.checked_add(8)? > packet_end {
                    return None;
                }
                let fragment = u16::from_be_bytes([packet[offset + 2], packet[offset + 3]]);
                // Allow atomic fragments only; do not parse fragmented UDP datagrams.
                if fragment & 0xfff9 != 0 {
                    return None;
                }
                next_header = packet[offset];
                offset += 8;
            }
            51 => {
                if offset.checked_add(2)? > packet_end {
                    return None;
                }
                let length = (packet[offset + 1] as usize + 2).checked_mul(4)?;
                if length < 8 || offset.checked_add(length)? > packet_end {
                    return None;
                }
                next_header = packet[offset];
                offset += length;
            }
            _ => return None,
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ipv4_udp(port: u16) -> Vec<u8> {
        let mut packet = vec![0u8; 32];
        packet[0] = 0x45;
        packet[2..4].copy_from_slice(&(32u16).to_be_bytes());
        packet[8] = 64;
        packet[9] = 17;
        packet[20..22].copy_from_slice(&53000u16.to_be_bytes());
        packet[22..24].copy_from_slice(&port.to_be_bytes());
        packet[24..26].copy_from_slice(&12u16.to_be_bytes());
        packet
    }

    fn ipv6_udp(port: u16) -> Vec<u8> {
        let mut packet = vec![0u8; 52];
        packet[0] = 0x60;
        packet[4..6].copy_from_slice(&12u16.to_be_bytes());
        packet[6] = 17;
        packet[40..42].copy_from_slice(&53000u16.to_be_bytes());
        packet[42..44].copy_from_slice(&port.to_be_bytes());
        packet[44..46].copy_from_slice(&12u16.to_be_bytes());
        packet
    }

    #[test]
    fn reads_ipv4_and_ipv6_udp_destination_ports() {
        assert_eq!(udp_destination_port(&ipv4_udp(443)), Some(443));
        assert_eq!(udp_destination_port(&ipv6_udp(53)), Some(53));
    }

    #[test]
    fn rejects_non_udp_and_truncated_packets() {
        let mut packet = ipv4_udp(443);
        packet[9] = 6;
        assert_eq!(udp_destination_port(&packet), None);
        assert_eq!(udp_destination_port(&[0x45, 0, 0]), None);
    }

    #[test]
    fn rejects_fragmented_ipv4_datagrams() {
        let mut packet = ipv4_udp(443);
        packet[6..8].copy_from_slice(&0x2000u16.to_be_bytes());
        assert_eq!(udp_destination_port(&packet), None);
    }

    #[test]
    fn parses_ipv6_hop_by_hop_extension() {
        let mut packet = vec![0u8; 60];
        packet[0] = 0x60;
        packet[4..6].copy_from_slice(&20u16.to_be_bytes());
        packet[6] = 0; // Hop-by-Hop options
        packet[40] = 17;
        packet[41] = 0; // 8-byte extension
        packet[48..50].copy_from_slice(&53000u16.to_be_bytes());
        packet[50..52].copy_from_slice(&443u16.to_be_bytes());
        packet[52..54].copy_from_slice(&12u16.to_be_bytes());
        assert_eq!(udp_destination_port(&packet), Some(443));
    }

    #[test]
    fn rejects_fragmented_ipv6_datagrams() {
        let mut packet = vec![0u8; 60];
        packet[0] = 0x60;
        packet[4..6].copy_from_slice(&20u16.to_be_bytes());
        packet[6] = 44;
        packet[40] = 17;
        packet[42..44].copy_from_slice(&1u16.to_be_bytes());
        assert_eq!(udp_destination_port(&packet), None);
    }
}

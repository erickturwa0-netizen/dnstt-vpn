//! Cross-platform SOCKS5 CONNECT transport used by tunnel adapters.

use std::io;
use std::net::SocketAddr;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// Establish a no-auth SOCKS5 CONNECT stream through a local proxy.
///
/// `no_delay` is intended for latency-sensitive local relay paths. The caller
/// owns the returned stream and decides how to relay or account for its bytes.
pub async fn socks5_connect(
    proxy_host: &str,
    proxy_port: u16,
    target: SocketAddr,
    no_delay: bool,
) -> io::Result<TcpStream> {
    if proxy_host.trim().is_empty() || proxy_port == 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "Invalid SOCKS5 proxy endpoint"));
    }

    let mut stream = TcpStream::connect((proxy_host, proxy_port)).await?;
    if no_delay {
        stream.set_nodelay(true)?;
    }

    stream.write_all(&[0x05, 0x01, 0x00]).await?;
    let mut greeting = [0u8; 2];
    stream.read_exact(&mut greeting).await?;
    if greeting != [0x05, 0x00] {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "SOCKS5 no-auth method rejected",
        ));
    }

    let mut request = Vec::with_capacity(22);
    request.extend_from_slice(&[0x05, 0x01, 0x00]);
    match target.ip() {
        std::net::IpAddr::V4(address) => {
            request.push(0x01);
            request.extend_from_slice(&address.octets());
        }
        std::net::IpAddr::V6(address) => {
            request.push(0x04);
            request.extend_from_slice(&address.octets());
        }
    }
    request.extend_from_slice(&target.port().to_be_bytes());
    stream.write_all(&request).await?;

    let mut response = [0u8; 4];
    stream.read_exact(&mut response).await?;
    if response[0] != 0x05 || response[1] != 0x00 {
        return Err(io::Error::new(
            io::ErrorKind::ConnectionRefused,
            format!("SOCKS5 CONNECT rejected with status {}", response[1]),
        ));
    }

    match response[3] {
        0x01 => {
            let mut rest = [0u8; 6];
            stream.read_exact(&mut rest).await?;
        }
        0x03 => {
            let mut length = [0u8; 1];
            stream.read_exact(&mut length).await?;
            let mut rest = vec![0u8; length[0] as usize + 2];
            stream.read_exact(&mut rest).await?;
        }
        0x04 => {
            let mut rest = [0u8; 18];
            stream.read_exact(&mut rest).await?;
        }
        value => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("SOCKS5 returned unknown address type {value}"),
            ));
        }
    }

    Ok(stream)
}

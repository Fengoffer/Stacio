pub mod libssh2_channel;
pub mod mock_channel;
pub mod socks5;

use std::collections::BTreeSet;
use std::io;
use std::net::{TcpListener, ToSocketAddrs};

/// Hold every resolved listener together. Falling back to the first free
/// address can leave the same hostname and port serving a different process.
pub(crate) fn bind_listeners(host: &str, mut port: u16) -> io::Result<Vec<TcpListener>> {
    let addresses: BTreeSet<_> = (host, port).to_socket_addrs()?.collect();
    if addresses.is_empty() {
        return Err(io::Error::from(io::ErrorKind::AddrNotAvailable));
    }
    let mut listeners = Vec::with_capacity(addresses.len());
    for mut address in addresses {
        address.set_port(port);
        let listener = TcpListener::bind(address)?;
        if port == 0 {
            port = listener.local_addr()?.port();
        }
        listener.set_nonblocking(true)?;
        listeners.push(listener);
    }
    Ok(listeners)
}

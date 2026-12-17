use crate::domain::tunnel::{TunnelError, TunnelKind, TunnelProfile};
use crate::infrastructure::ssh::libssh2_transport::{
    with_temporary_blocking, Libssh2ConnectedSession,
};
use crate::infrastructure::tunnel::socks5::{
    parse_socks5_client_hello, parse_socks5_connect_request, socks5_failure_response,
    SOCKS5_CONNECT_SUCCESS_RESPONSE, SOCKS5_GENERAL_FAILURE_RESPONSE,
    SOCKS5_NO_ACCEPTABLE_METHODS_RESPONSE, SOCKS5_NO_AUTH_RESPONSE,
};
use crate::services::tunnel_service::{
    check_tunnel_local_port_available, ManagedTunnelWorker, TunnelChannel, TunnelRuntimeTick,
};
use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream, ToSocketAddrs};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};
use tokio::sync::oneshot;

const MAX_TUNNEL_PENDING_BYTES: usize = 4 * 1024 * 1024;
const MAX_TUNNEL_CONNECTIONS: usize = 1024;
const MAX_TUNNEL_POLL_BYTES: usize = 256 * 1024;
const DIRECT_TCPIP_TIMEOUT: Duration = Duration::from_secs(8);
const MAX_TUNNEL_HANDSHAKE_AGE: Duration = Duration::from_secs(30);
// A dynamic tunnel may have many SOCKS clients waiting for an SSH direct-tcpip
// channel. Keep each pump tick bounded so one burst of clients cannot starve
// established connections (a channel open may wait for libssh2 progress).
const MAX_TUNNEL_HANDSHAKES_PER_POLL: usize = 8;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Libssh2TunnelOpenRequest {
    pub remote_host: String,
    pub remote_port: u16,
    pub origin_host: String,
    pub origin_port: u16,
}

impl Libssh2TunnelOpenRequest {
    pub fn from_profile(profile: &TunnelProfile) -> Result<Self, TunnelError> {
        match profile.kind {
            TunnelKind::Local => Ok(Self {
                remote_host: profile.remote_host.clone(),
                remote_port: profile.remote_port,
                origin_host: profile.local_host.clone(),
                origin_port: profile.local_port,
            }),
            TunnelKind::Remote | TunnelKind::Dynamic => Err(TunnelError::SshFailed),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Libssh2RemoteForwardListenRequest {
    pub bind_host: String,
    pub bind_port: u16,
    pub target_host: String,
    pub target_port: u16,
}

impl Libssh2RemoteForwardListenRequest {
    pub fn from_profile(profile: &TunnelProfile) -> Result<Self, TunnelError> {
        match profile.kind {
            TunnelKind::Remote => Ok(Self {
                bind_host: profile.remote_host.clone(),
                bind_port: profile.remote_port,
                target_host: profile.local_host.clone(),
                target_port: profile.local_port,
            }),
            TunnelKind::Local | TunnelKind::Dynamic => Err(TunnelError::SshFailed),
        }
    }
}

pub struct Libssh2TunnelAdapter;

impl Libssh2TunnelAdapter {
    pub fn new() -> Self {
        Self
    }
}

impl Default for Libssh2TunnelAdapter {
    fn default() -> Self {
        Self::new()
    }
}

impl TunnelChannel for Libssh2TunnelAdapter {
    fn start(&self, profile: &TunnelProfile) -> Result<(), TunnelError> {
        check_tunnel_local_port_available(profile.clone())?;
        match profile.kind {
            TunnelKind::Local => {
                Libssh2TunnelOpenRequest::from_profile(profile)?;
            }
            TunnelKind::Remote => {
                Libssh2RemoteForwardListenRequest::from_profile(profile)?;
            }
            TunnelKind::Dynamic => return Err(TunnelError::SshFailed),
        }
        Err(TunnelError::SshFailed)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TunnelCopyStats {
    pub client_to_remote_bytes: u64,
    pub remote_to_client_bytes: u64,
    pub client_closed: bool,
    pub remote_closed: bool,
}

pub trait TunnelStream: Read + Write {
    fn shutdown_write(&mut self) -> io::Result<()>;
}

impl TunnelStream for TcpStream {
    fn shutdown_write(&mut self) -> io::Result<()> {
        self.shutdown(Shutdown::Write)
    }
}

impl TunnelStream for ssh2::Channel {
    fn shutdown_write(&mut self) -> io::Result<()> {
        self.send_eof().map_err(Into::into)
    }
}

#[derive(Default)]
struct TunnelCopyDirection {
    pending: Vec<u8>,
    read_eof: bool,
    finished: bool,
}

impl TunnelCopyDirection {
    fn poll(
        &mut self,
        source: &mut impl TunnelStream,
        destination: &mut impl TunnelStream,
    ) -> io::Result<u64> {
        if self.finished {
            return Ok(0);
        }
        let written = if self.read_eof {
            0
        } else {
            let (written, eof) = pump_direction(source, destination, &mut self.pending)?;
            self.read_eof = eof;
            written
        };
        // The peer must see EOF even while the reverse direction remains open.
        // pump_direction reads EOF only after all buffered data has been sent.
        if self.read_eof {
            match destination.shutdown_write() {
                Ok(()) => self.finished = true,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => (),
                Err(error) => return Err(error),
            }
        }
        Ok(written)
    }
}

pub struct TunnelCopyPump<C, R> {
    client: C,
    remote: R,
    client_to_remote: TunnelCopyDirection,
    remote_to_client: TunnelCopyDirection,
}

impl<C: TunnelStream, R: TunnelStream> TunnelCopyPump<C, R> {
    pub fn new(client: C, remote: R) -> Self {
        Self {
            client,
            remote,
            client_to_remote: TunnelCopyDirection::default(),
            remote_to_client: TunnelCopyDirection::default(),
        }
    }

    fn enqueue_client_to_remote(&mut self, bytes: &[u8]) {
        self.client_to_remote.pending.extend_from_slice(bytes);
    }

    fn enqueue_remote_to_client(&mut self, bytes: &[u8]) {
        self.remote_to_client.pending.extend_from_slice(bytes);
    }

    pub fn poll_once(&mut self) -> io::Result<TunnelCopyStats> {
        let client_to_remote_bytes = self
            .client_to_remote
            .poll(&mut self.client, &mut self.remote)?;
        let remote_to_client_bytes = self
            .remote_to_client
            .poll(&mut self.remote, &mut self.client)?;

        Ok(TunnelCopyStats {
            client_to_remote_bytes,
            remote_to_client_bytes,
            client_closed: self.client_to_remote.finished,
            remote_closed: self.remote_to_client.finished,
        })
    }

    pub fn client(&self) -> &C {
        &self.client
    }

    pub fn remote(&self) -> &R {
        &self.remote
    }

    pub fn is_closed(&self) -> bool {
        self.client_to_remote.finished && self.remote_to_client.finished
    }

    #[cfg(test)]
    pub fn into_parts(self) -> (C, R) {
        (self.client, self.remote)
    }
}

fn pump_direction<R, W>(
    reader: &mut R,
    writer: &mut W,
    pending: &mut Vec<u8>,
) -> io::Result<(u64, bool)>
where
    R: Read,
    W: Write,
{
    let written = flush_pending(writer, pending)?;
    if !pending.is_empty() {
        return Ok((written, false));
    }

    let mut buffer = [0_u8; 16 * 1024];
    let mut total_written = written;
    let mut total_read = 0;
    loop {
        if total_read >= MAX_TUNNEL_POLL_BYTES {
            break;
        }
        match reader.read(&mut buffer) {
            Ok(0) => return Ok((total_written, true)),
            Ok(bytes_read) => {
                total_read += bytes_read;
                if pending.len().saturating_add(bytes_read) > MAX_TUNNEL_PENDING_BYTES {
                    return Err(io::Error::other("tunnel backpressure buffer exceeded"));
                }
                pending.extend_from_slice(&buffer[..bytes_read]);
                total_written += flush_pending(writer, pending)?;
                if !pending.is_empty() {
                    break;
                }
                // A short nonblocking read is a natural fairness boundary.
                // Continue batching only while the peer is filling buffers;
                // this also avoids turning an immediately closing stream into
                // a same-tick double EOF.
                if bytes_read < buffer.len() {
                    break;
                }
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
            Err(error) => return Err(error),
        }
    }
    Ok((total_written, false))
}

fn flush_pending<W>(writer: &mut W, pending: &mut Vec<u8>) -> io::Result<u64>
where
    W: Write,
{
    let mut written = 0_u64;
    while !pending.is_empty() {
        match writer.write(pending) {
            Ok(0) => return Err(io::Error::from(io::ErrorKind::WriteZero)),
            Ok(bytes_written) => {
                pending.drain(..bytes_written);
                written += bytes_written as u64;
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
            Err(error) => return Err(error),
        }
    }
    Ok(written)
}

pub struct AcceptedTunnelClient<C> {
    pub stream: C,
    pub origin_host: String,
    pub origin_port: u16,
}

impl<C> AcceptedTunnelClient<C> {
    pub fn new(stream: C, origin_host: String, origin_port: u16) -> Self {
        Self {
            stream,
            origin_host,
            origin_port,
        }
    }
}

pub trait TunnelClientAcceptor {
    type Client: TunnelStream;

    fn accept(&mut self) -> io::Result<Option<AcceptedTunnelClient<Self::Client>>>;
}

pub trait TunnelRemoteChannelOpener {
    type Remote: TunnelStream;

    fn open_channel(&mut self, request: Libssh2TunnelOpenRequest) -> io::Result<Self::Remote>;

    fn keepalive(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub trait RemoteForwardChannelAcceptor {
    type Remote: TunnelStream;

    fn accept(&mut self) -> io::Result<Option<Self::Remote>>;

    fn keepalive(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub trait TunnelTargetConnector {
    type Target: TunnelStream;

    fn connect(&mut self, host: &str, port: u16) -> io::Result<Self::Target>;
}

pub struct TcpTunnelClientAcceptor {
    listeners: Vec<TcpListener>,
    next_listener: usize,
}

impl TcpTunnelClientAcceptor {
    pub fn bind(host: &str, port: u16) -> io::Result<Self> {
        Ok(Self {
            listeners: super::bind_listeners(host, port)?,
            next_listener: 0,
        })
    }

    pub fn from_listener(listener: TcpListener) -> io::Result<Self> {
        listener.set_nonblocking(true)?;
        Ok(Self {
            listeners: vec![listener],
            next_listener: 0,
        })
    }
}

impl TunnelClientAcceptor for TcpTunnelClientAcceptor {
    type Client = TcpStream;

    fn accept(&mut self) -> io::Result<Option<AcceptedTunnelClient<Self::Client>>> {
        for _ in 0..self.listeners.len() {
            let index = self.next_listener;
            self.next_listener = (index + 1) % self.listeners.len();
            match self.listeners[index].accept() {
                Ok((stream, address)) => {
                    stream.set_nonblocking(true)?;
                    let _ = stream.set_nodelay(true);
                    return Ok(Some(AcceptedTunnelClient::new(
                        stream,
                        address.ip().to_string(),
                        address.port(),
                    )));
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => continue,
                Err(error) => return Err(error),
            }
        }
        Ok(None)
    }
}

pub struct Libssh2DirectTcpIpOpener {
    session: Option<Libssh2ConnectedSession>,
    opened_count: usize,
    opening_since: Option<Instant>,
    abandoned: Option<Libssh2TunnelOpenRequest>,
}

impl Libssh2DirectTcpIpOpener {
    pub fn new(session: Libssh2ConnectedSession) -> Self {
        Self {
            session: Some(session),
            opened_count: 0,
            opening_since: None,
            abandoned: None,
        }
    }

    #[cfg(test)]
    pub fn new_for_testing() -> Self {
        Self {
            session: None,
            opened_count: 0,
            opening_since: None,
            abandoned: None,
        }
    }

    pub fn opened_count(&self) -> usize {
        self.opened_count
    }

    fn try_open(&self, request: &Libssh2TunnelOpenRequest) -> io::Result<ssh2::Channel> {
        let Some(session) = self.session.as_ref() else {
            return Err(io::Error::from(io::ErrorKind::NotConnected));
        };
        // Never wait under the shared pump lock, even for an unreachable target.
        with_temporary_blocking(session.session(), false, || {
            session.session().channel_direct_tcpip(
                &request.remote_host,
                request.remote_port,
                Some((&request.origin_host, request.origin_port)),
            )
        })
        .map_err(|error| {
            let error = io::Error::from(error);
            if is_would_block_io_error(&error) {
                io::Error::from(io::ErrorKind::WouldBlock)
            } else {
                error
            }
        })
    }
}

impl TunnelRemoteChannelOpener for Libssh2DirectTcpIpOpener {
    type Remote = ssh2::Channel;

    fn open_channel(&mut self, request: Libssh2TunnelOpenRequest) -> io::Result<Self::Remote> {
        // The next client must never inherit an unfinished direct-tcpip request.
        if self.abandoned.is_some() {
            return Err(io::Error::from(io::ErrorKind::ConnectionRefused));
        }
        let started = self.opening_since.take().unwrap_or_else(Instant::now);
        let result = self.try_open(&request);
        let pending = matches!(&result, Err(e) if e.kind() == io::ErrorKind::WouldBlock);
        if started.elapsed() >= DIRECT_TCPIP_TIMEOUT {
            if pending {
                self.abandoned = Some(request);
            }
            return Err(io::Error::from(io::ErrorKind::TimedOut));
        }
        if pending {
            self.opening_since = Some(started);
        } else if result.is_ok() {
            self.opened_count += 1;
        }
        result
    }

    fn keepalive(&mut self) -> io::Result<()> {
        // libssh2 has no per-request cancellation. Finish the abandoned open
        // on later ticks and discard its channel without disturbing live ones.
        if let Some(request) = self.abandoned.take() {
            if matches!(self.try_open(&request), Err(e) if e.kind() == io::ErrorKind::WouldBlock) {
                self.abandoned = Some(request);
            }
        }
        if let Some(session) = &self.session {
            send_tunnel_keepalive(session.session())?;
        }
        Ok(())
    }
}

fn is_would_block_io_error(error: &io::Error) -> bool {
    if error.kind() == io::ErrorKind::WouldBlock {
        return true;
    }
    let lowered = error.to_string().to_ascii_lowercase();
    lowered.contains("would block")
        || lowered.contains("operation would block")
        || lowered.contains("session(-37)")
}

fn send_tunnel_keepalive(session: &ssh2::Session) -> io::Result<()> {
    match session.keepalive_send() {
        Ok(_) => Ok(()),
        Err(error) => {
            let io_error: io::Error = error.into();
            if is_would_block_io_error(&io_error) {
                Ok(())
            } else {
                Err(io_error)
            }
        }
    }
}

pub struct Libssh2RemoteForwardListener {
    _session: Libssh2ConnectedSession,
    listener: ssh2::Listener,
    bound_port: u16,
}

impl Libssh2RemoteForwardListener {
    pub fn listen(session: Libssh2ConnectedSession, profile: &TunnelProfile) -> io::Result<Self> {
        let request = Libssh2RemoteForwardListenRequest::from_profile(profile)
            .map_err(|error| io::Error::other(error.to_string()))?;
        let bind_host = request.bind_host.trim();
        let host = if bind_host.is_empty() {
            None
        } else {
            Some(bind_host)
        };
        let (listener, bound_port) = session
            .session()
            .channel_forward_listen(request.bind_port, host, Some(128))
            .map_err(|error| io::Error::other(error.to_string()))?;
        session.session().set_blocking(false);
        Ok(Self {
            _session: session,
            listener,
            bound_port,
        })
    }

    pub fn bound_port(&self) -> u16 {
        self.bound_port
    }
}

impl RemoteForwardChannelAcceptor for Libssh2RemoteForwardListener {
    type Remote = ssh2::Channel;

    fn accept(&mut self) -> io::Result<Option<Self::Remote>> {
        match self.listener.accept() {
            Ok(channel) => Ok(Some(channel)),
            Err(error) => {
                let io_error: io::Error = error.into();
                if is_would_block_io_error(&io_error) {
                    Ok(None)
                } else {
                    Err(io_error)
                }
            }
        }
    }

    fn keepalive(&mut self) -> io::Result<()> {
        send_tunnel_keepalive(self._session.session())
    }
}

struct TargetDial {
    host: String,
    port: u16,
    reply: oneshot::Sender<io::Result<TcpStream>>,
}

impl TargetDial {
    fn run(&self) -> io::Result<TcpStream> {
        let mut last_error = io::Error::from(io::ErrorKind::InvalidInput);
        for address in (self.host.as_str(), self.port).to_socket_addrs()? {
            // A stopped tunnel can disappear while DNS is in flight.
            if self.reply.is_closed() {
                return Err(io::Error::from(io::ErrorKind::Interrupted));
            }
            match TcpStream::connect_timeout(&address, Duration::from_secs(1)) {
                Ok(stream) => {
                    stream.set_nonblocking(true)?;
                    let _ = stream.set_nodelay(true);
                    return Ok(stream);
                }
                Err(error) => last_error = error,
            }
        }
        Err(last_error)
    }
}

#[derive(Default)]
pub struct TcpTunnelTargetConnector {
    dialer: Option<mpsc::Sender<TargetDial>>,
    pending: Option<oneshot::Receiver<io::Result<TcpStream>>>,
}

impl TcpTunnelTargetConnector {
    pub fn new() -> Self {
        Self::default()
    }
}

impl TunnelTargetConnector for TcpTunnelTargetConnector {
    type Target = TcpStream;

    fn connect(&mut self, host: &str, port: u16) -> io::Result<Self::Target> {
        // One in-flight dial per reverse listener. DNS and TCP waits must not
        // hold up the shared pump, including already connected desktops.
        if let Some(mut pending) = self.pending.take() {
            return match pending.try_recv() {
                Ok(Err(e)) if e.kind() == io::ErrorKind::WouldBlock => {
                    Err(io::ErrorKind::TimedOut.into())
                }
                Ok(result) => result,
                Err(oneshot::error::TryRecvError::Empty) => {
                    self.pending = Some(pending);
                    Err(io::ErrorKind::WouldBlock.into())
                }
                Err(oneshot::error::TryRecvError::Closed) => Err(io::ErrorKind::BrokenPipe.into()),
            };
        }
        if self.dialer.is_none() {
            let (tx, rx) = mpsc::channel::<TargetDial>();
            thread::Builder::new()
                .name("stacio-tunnel-dial".into())
                .spawn(move || {
                    for dial in rx {
                        let result = dial.run();
                        let _ = dial.reply.send(result);
                    }
                })?;
            self.dialer = Some(tx);
        }
        let (reply, pending) = oneshot::channel();
        let dial = TargetDial {
            host: host.into(),
            port,
            reply,
        };
        if self.dialer.as_ref().unwrap().send(dial).is_err() {
            self.dialer = None;
            return Err(io::ErrorKind::BrokenPipe.into());
        }
        self.pending = Some(pending);
        Err(io::ErrorKind::WouldBlock.into())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LocalTunnelWorkerStats {
    pub accepted_connections: usize,
    pub active_connections: usize,
    pub client_to_remote_bytes: u64,
    pub remote_to_client_bytes: u64,
}

pub struct LocalTunnelWorker<A, O>
where
    A: TunnelClientAcceptor,
    O: TunnelRemoteChannelOpener,
{
    profile: TunnelProfile,
    acceptor: A,
    opener: O,
    pending_open: Option<AcceptedTunnelClient<A::Client>>,
    connections: Vec<TunnelCopyPump<A::Client, O::Remote>>,
}

impl<A, O> LocalTunnelWorker<A, O>
where
    A: TunnelClientAcceptor,
    O: TunnelRemoteChannelOpener,
{
    pub fn new(profile: TunnelProfile, acceptor: A, opener: O) -> Self {
        Self {
            profile,
            acceptor,
            opener,
            pending_open: None,
            connections: Vec::new(),
        }
    }

    pub fn poll_once(&mut self) -> io::Result<LocalTunnelWorkerStats> {
        self.opener.keepalive()?;
        let mut accepted_connections = 0;
        if self.pending_open.is_none() && self.connections.len() < MAX_TUNNEL_CONNECTIONS {
            self.pending_open = self.acceptor.accept()?;
        }
        if let Some(accepted) = self.pending_open.take() {
            let mut request = Libssh2TunnelOpenRequest::from_profile(&self.profile)
                .map_err(|error| io::Error::other(error.to_string()))?;
            request.origin_host = accepted.origin_host.clone();
            request.origin_port = accepted.origin_port;
            match self.opener.open_channel(request) {
                Ok(remote) => {
                    self.connections
                        .push(TunnelCopyPump::new(accepted.stream, remote));
                    accepted_connections += 1;
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    self.pending_open = Some(accepted);
                }
                Err(_) => {} // A refused target only affects the requesting client.
            }
        }

        let mut client_to_remote_bytes = 0;
        let mut remote_to_client_bytes = 0;
        let mut index = 0;
        while index < self.connections.len() {
            match self.connections[index].poll_once() {
                Ok(stats) => {
                    client_to_remote_bytes += stats.client_to_remote_bytes;
                    remote_to_client_bytes += stats.remote_to_client_bytes;
                    if self.connections[index].is_closed() {
                        self.connections.remove(index);
                    } else {
                        index += 1;
                    }
                }
                Err(_) => {
                    self.connections.remove(index);
                }
            }
        }

        Ok(LocalTunnelWorkerStats {
            accepted_connections,
            active_connections: self.connections.len(),
            client_to_remote_bytes,
            remote_to_client_bytes,
        })
    }

    pub fn opener(&self) -> &O {
        &self.opener
    }
}

pub struct RemoteTunnelWorker<A, C>
where
    A: RemoteForwardChannelAcceptor,
    C: TunnelTargetConnector,
{
    profile: TunnelProfile,
    acceptor: A,
    connector: C,
    pending_remote: Option<A::Remote>,
    connections: Vec<TunnelCopyPump<A::Remote, C::Target>>,
}

impl<A, C> RemoteTunnelWorker<A, C>
where
    A: RemoteForwardChannelAcceptor,
    C: TunnelTargetConnector,
{
    pub fn new(profile: TunnelProfile, acceptor: A, connector: C) -> Self {
        Self {
            profile,
            acceptor,
            connector,
            pending_remote: None,
            connections: Vec::new(),
        }
    }

    pub fn poll_once(&mut self) -> io::Result<LocalTunnelWorkerStats> {
        debug_assert!(matches!(self.profile.kind, TunnelKind::Remote));
        self.acceptor.keepalive()?;
        let mut accepted_connections = 0;
        if self.pending_remote.is_none() && self.connections.len() < MAX_TUNNEL_CONNECTIONS {
            self.pending_remote = self.acceptor.accept()?;
            accepted_connections = usize::from(self.pending_remote.is_some());
        }
        if let Some(remote) = self.pending_remote.take() {
            match self
                .connector
                .connect(&self.profile.local_host, self.profile.local_port)
            {
                Ok(target) => self.connections.push(TunnelCopyPump::new(remote, target)),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    self.pending_remote = Some(remote)
                }
                Err(_) => {} // A local target failure affects only this channel.
            }
        }

        let mut client_to_remote_bytes = 0;
        let mut remote_to_client_bytes = 0;
        let mut index = 0;
        while index < self.connections.len() {
            match self.connections[index].poll_once() {
                Ok(stats) => {
                    client_to_remote_bytes += stats.client_to_remote_bytes;
                    remote_to_client_bytes += stats.remote_to_client_bytes;
                    if self.connections[index].is_closed() {
                        self.connections.remove(index);
                    } else {
                        index += 1;
                    }
                }
                Err(_) => {
                    self.connections.remove(index);
                }
            }
        }

        Ok(LocalTunnelWorkerStats {
            accepted_connections,
            active_connections: self.connections.len(),
            client_to_remote_bytes,
            remote_to_client_bytes,
        })
    }

    pub fn connector(&self) -> &C {
        &self.connector
    }
}

pub struct DynamicSocksTunnelWorker<A, O>
where
    A: TunnelClientAcceptor,
    O: TunnelRemoteChannelOpener,
{
    profile: TunnelProfile,
    acceptor: A,
    opener: O,
    pending_clients: VecDeque<DynamicSocksPendingClient<A::Client>>,
    connections: Vec<TunnelCopyPump<A::Client, O::Remote>>,
    #[cfg(test)]
    completed_clients: Vec<A::Client>,
    #[cfg(test)]
    completed_remotes: Vec<O::Remote>,
}

impl<A, O> DynamicSocksTunnelWorker<A, O>
where
    A: TunnelClientAcceptor,
    O: TunnelRemoteChannelOpener,
{
    pub fn new(profile: TunnelProfile, acceptor: A, opener: O) -> Self {
        Self {
            profile,
            acceptor,
            opener,
            pending_clients: VecDeque::new(),
            connections: Vec::new(),
            #[cfg(test)]
            completed_clients: Vec::new(),
            #[cfg(test)]
            completed_remotes: Vec::new(),
        }
    }

    pub fn poll_once(&mut self) -> io::Result<LocalTunnelWorkerStats> {
        debug_assert!(matches!(self.profile.kind, TunnelKind::Dynamic));
        self.opener.keepalive()?;
        let mut accepted_connections = 0;
        if let Some(accepted) = self.acceptor.accept()? {
            if self.pending_clients.len() + self.connections.len() < MAX_TUNNEL_CONNECTIONS {
                accepted_connections += 1;
                self.pending_clients
                    .push_back(DynamicSocksPendingClient::new(accepted));
            }
        }

        let mut client_to_remote_bytes = self.poll_pending_clients();
        let mut remote_to_client_bytes = 0;

        // Browser engines open and close many short-lived connections while a
        // page is loading. A reset on one connection is expected and must not
        // tear down the listener or every other in-flight request.
        let mut index = 0;
        while index < self.connections.len() {
            match self.connections[index].poll_once() {
                Ok(stats) => {
                    client_to_remote_bytes += stats.client_to_remote_bytes;
                    remote_to_client_bytes += stats.remote_to_client_bytes;
                    if self.connections[index].is_closed() {
                        let connection = self.connections.remove(index);
                        #[cfg(test)]
                        {
                            let (client, remote) = connection.into_parts();
                            self.completed_clients.push(client);
                            self.completed_remotes.push(remote);
                        }
                        #[cfg(not(test))]
                        drop(connection);
                    } else {
                        index += 1;
                    }
                }
                Err(_) => {
                    let connection = self.connections.remove(index);
                    #[cfg(test)]
                    {
                        let (client, remote) = connection.into_parts();
                        self.completed_clients.push(client);
                        self.completed_remotes.push(remote);
                    }
                    #[cfg(not(test))]
                    drop(connection);
                }
            }
        }

        Ok(LocalTunnelWorkerStats {
            accepted_connections,
            active_connections: self.pending_clients.len() + self.connections.len(),
            client_to_remote_bytes,
            remote_to_client_bytes,
        })
    }

    pub fn opener(&self) -> &O {
        &self.opener
    }

    #[cfg(test)]
    pub fn completed_client(&self, index: usize) -> &A::Client {
        if index < self.completed_clients.len() {
            &self.completed_clients[index]
        } else {
            self.connections[index - self.completed_clients.len()].client()
        }
    }

    #[cfg(test)]
    pub fn completed_remote(&self, index: usize) -> &O::Remote {
        if index < self.completed_remotes.len() {
            &self.completed_remotes[index]
        } else {
            self.connections[index - self.completed_remotes.len()].remote()
        }
    }

    fn poll_pending_clients(&mut self) -> u64 {
        let budget = self
            .pending_clients
            .len()
            .min(MAX_TUNNEL_HANDSHAKES_PER_POLL);
        let mut buffered_client_to_remote_bytes = 0;
        for _ in 0..budget {
            let pending = self
                .pending_clients
                .pop_front()
                .expect("pending handshake budget matches queue length");
            match pending.poll(&mut self.opener) {
                Ok(DynamicSocksPendingResult::Opening(pending)) => {
                    // libssh2 retains the current direct-tcpip request on EAGAIN.
                    // Never assign its response to a different SOCKS client.
                    self.pending_clients.push_front(pending);
                    break;
                }
                Ok(DynamicSocksPendingResult::Pending(pending)) => {
                    self.pending_clients.push_back(pending);
                }
                Ok(DynamicSocksPendingResult::Connected {
                    pump,
                    client_to_remote_bytes,
                }) => {
                    buffered_client_to_remote_bytes += client_to_remote_bytes;
                    self.connections.push(pump);
                }
                Ok(DynamicSocksPendingResult::Completed(_client)) => {
                    #[cfg(test)]
                    {
                        self.completed_clients.push(_client);
                    }
                }
                Err(_) => {
                    // The browser may close a SOCKS connection while its
                    // request is being negotiated. Treat that as a
                    // connection-scoped failure and keep accepting new ones.
                }
            }
        }
        buffered_client_to_remote_bytes
    }
}

struct DynamicSocksPendingClient<C> {
    stream: C,
    origin_host: String,
    origin_port: u16,
    buffer: Vec<u8>,
    auth_response_sent: bool,
    opening: bool,
    accepted_at: Instant,
    pending_response: Vec<u8>,
    close_after_response: bool,
}

impl<C> DynamicSocksPendingClient<C>
where
    C: TunnelStream,
{
    fn new(accepted: AcceptedTunnelClient<C>) -> Self {
        Self {
            stream: accepted.stream,
            origin_host: accepted.origin_host,
            origin_port: accepted.origin_port,
            buffer: Vec::new(),
            auth_response_sent: false,
            opening: false,
            accepted_at: Instant::now(),
            pending_response: Vec::new(),
            close_after_response: false,
        }
    }

    fn poll<O>(mut self, opener: &mut O) -> io::Result<DynamicSocksPendingResult<C, O::Remote>>
    where
        O: TunnelRemoteChannelOpener,
    {
        if !self.opening && self.accepted_at.elapsed() >= MAX_TUNNEL_HANDSHAKE_AGE {
            return Ok(DynamicSocksPendingResult::Completed(self.stream));
        }
        if !self.pending_response.is_empty() {
            flush_pending(&mut self.stream, &mut self.pending_response)?;
            if !self.pending_response.is_empty() {
                return Ok(DynamicSocksPendingResult::Pending(self));
            }
            if self.close_after_response {
                return Ok(DynamicSocksPendingResult::Completed(self.stream));
            }
            self.auth_response_sent = true;
        }
        let observed_eof = read_available_socks5_bytes(&mut self.stream, &mut self.buffer)?;
        let hello = match parse_socks5_client_hello(&self.buffer) {
            Ok(hello) => hello,
            Err(error) if error == "incomplete_frame" => {
                if observed_eof {
                    return Ok(DynamicSocksPendingResult::Completed(self.stream));
                }
                return Ok(DynamicSocksPendingResult::Pending(self));
            }
            Err(error) if error == "unsupported_auth_method" => {
                self.pending_response
                    .extend_from_slice(&SOCKS5_NO_ACCEPTABLE_METHODS_RESPONSE);
                self.close_after_response = true;
                flush_pending(&mut self.stream, &mut self.pending_response)?;
                return if self.pending_response.is_empty() {
                    Ok(DynamicSocksPendingResult::Completed(self.stream))
                } else {
                    Ok(DynamicSocksPendingResult::Pending(self))
                };
            }
            Err(_) => {
                self.pending_response
                    .extend_from_slice(socks5_failure_response("invalid"));
                self.close_after_response = true;
                flush_pending(&mut self.stream, &mut self.pending_response)?;
                return if self.pending_response.is_empty() {
                    Ok(DynamicSocksPendingResult::Completed(self.stream))
                } else {
                    Ok(DynamicSocksPendingResult::Pending(self))
                };
            }
        };

        if !self.auth_response_sent {
            self.pending_response
                .extend_from_slice(&SOCKS5_NO_AUTH_RESPONSE);
            flush_pending(&mut self.stream, &mut self.pending_response)?;
            if !self.pending_response.is_empty() {
                return Ok(DynamicSocksPendingResult::Pending(self));
            }
            self.auth_response_sent = true;
        }

        let connect = match parse_socks5_connect_request(&self.buffer[hello.consumed..]) {
            Ok(connect) => connect,
            Err(error) if error == "incomplete_frame" => {
                if observed_eof {
                    return Ok(DynamicSocksPendingResult::Completed(self.stream));
                }
                return Ok(DynamicSocksPendingResult::Pending(self));
            }
            Err(error) => {
                self.pending_response
                    .extend_from_slice(socks5_failure_response(&error));
                self.close_after_response = true;
                flush_pending(&mut self.stream, &mut self.pending_response)?;
                return if self.pending_response.is_empty() {
                    Ok(DynamicSocksPendingResult::Completed(self.stream))
                } else {
                    Ok(DynamicSocksPendingResult::Pending(self))
                };
            }
        };

        let payload_start = hello.consumed + connect.consumed;
        let remote = match opener.open_channel(Libssh2TunnelOpenRequest {
            remote_host: normalized_socks_target_host(connect.target_host()),
            remote_port: connect.target_port,
            origin_host: self.origin_host.clone(),
            origin_port: self.origin_port,
        }) {
            Ok(remote) => remote,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                self.opening = true;
                return Ok(DynamicSocksPendingResult::Opening(self));
            }
            Err(_) => {
                self.opening = false;
                self.pending_response
                    .extend_from_slice(&SOCKS5_GENERAL_FAILURE_RESPONSE);
                self.close_after_response = true;
                flush_pending(&mut self.stream, &mut self.pending_response)?;
                return if self.pending_response.is_empty() {
                    Ok(DynamicSocksPendingResult::Completed(self.stream))
                } else {
                    Ok(DynamicSocksPendingResult::Pending(self))
                };
            }
        };
        let mut pump = TunnelCopyPump::new(self.stream, remote);
        pump.enqueue_remote_to_client(&SOCKS5_CONNECT_SUCCESS_RESPONSE);
        pump.enqueue_client_to_remote(&self.buffer[payload_start..]);
        Ok(DynamicSocksPendingResult::Connected {
            pump,
            client_to_remote_bytes: 0,
        })
    }
}

fn normalized_socks_target_host(host: String) -> String {
    const IPV4_TRANSPORT_PREFIX: &str = "stacio-ipv4-";
    const LOCALHOST_TRANSPORT_HOST: &str = "stacio-host-localhost-x.invalid";
    const IPV6_TRANSPORT_PREFIX: &str = "stacio-ipv6-";
    const IPV6_TRANSPORT_SUFFIX: &str = "-x.invalid";
    const TRANSPORT_HOST_SUFFIX: &str = "-x.invalid";
    let normalized_host = host.to_ascii_lowercase();

    if let Some(encoded) = normalized_host
        .strip_prefix(IPV4_TRANSPORT_PREFIX)
        .and_then(|value| value.strip_suffix(TRANSPORT_HOST_SUFFIX))
    {
        let octets = encoded
            .split('-')
            .map(|octet| octet.parse::<u8>().ok())
            .collect::<Option<Vec<_>>>();
        if let Some(octets) = octets.filter(|octets| octets.len() == 4) {
            return octets
                .iter()
                .map(u8::to_string)
                .collect::<Vec<_>>()
                .join(".");
        }
    }

    if normalized_host == LOCALHOST_TRANSPORT_HOST {
        return "localhost".to_string();
    }

    if let Some(encoded) = normalized_host
        .strip_prefix(IPV6_TRANSPORT_PREFIX)
        .and_then(|value| value.strip_suffix(IPV6_TRANSPORT_SUFFIX))
    {
        if !encoded.is_empty()
            && encoded.chars().all(|character| {
                character.is_ascii_hexdigit() || character == '-' || character == '.'
            })
        {
            let decoded = encoded.replace('-', ":");
            if decoded.contains(':') {
                return decoded;
            }
        }
    }

    let Some(without_root_label) = normalized_host.strip_suffix('.') else {
        return normalized_host;
    };
    if without_root_label.is_empty() {
        normalized_host
    } else {
        without_root_label.to_string()
    }
}

enum DynamicSocksPendingResult<C, R> {
    Pending(DynamicSocksPendingClient<C>),
    Opening(DynamicSocksPendingClient<C>),
    Connected {
        pump: TunnelCopyPump<C, R>,
        client_to_remote_bytes: u64,
    },
    Completed(C),
}

fn read_available_socks5_bytes<R>(reader: &mut R, buffer: &mut Vec<u8>) -> io::Result<bool>
where
    R: Read,
{
    let mut chunk = [0_u8; 512];
    loop {
        if socks5_buffer_has_decision(buffer) {
            return Ok(false);
        }

        match reader.read(&mut chunk) {
            Ok(0) => return Ok(true),
            Ok(bytes_read) => {
                buffer.extend_from_slice(&chunk[..bytes_read]);
                if !socks5_buffer_has_decision(buffer) && buffer.len() > 1024 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "socks5_handshake_too_large",
                    ));
                }
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(false),
            Err(error) => return Err(error),
        }
    }
}

fn socks5_buffer_has_decision(buffer: &[u8]) -> bool {
    match parse_socks5_client_hello(buffer) {
        Ok(hello) => match parse_socks5_connect_request(&buffer[hello.consumed..]) {
            Ok(_) => true,
            Err(error) => error != "incomplete_frame",
        },
        Err(error) => error != "incomplete_frame",
    }
}

impl<A, O> ManagedTunnelWorker for DynamicSocksTunnelWorker<A, O>
where
    A: TunnelClientAcceptor,
    O: TunnelRemoteChannelOpener,
{
    fn poll_once(&mut self) -> Result<TunnelRuntimeTick, TunnelError> {
        DynamicSocksTunnelWorker::poll_once(self)
            .map(|stats| TunnelRuntimeTick {
                accepted_connections: stats.accepted_connections,
                active_connections: stats.active_connections,
                client_to_remote_bytes: stats.client_to_remote_bytes,
                remote_to_client_bytes: stats.remote_to_client_bytes,
            })
            .map_err(|_| TunnelError::SshFailed)
    }
}

impl<A, O> ManagedTunnelWorker for LocalTunnelWorker<A, O>
where
    A: TunnelClientAcceptor,
    O: TunnelRemoteChannelOpener,
{
    fn poll_once(&mut self) -> Result<TunnelRuntimeTick, TunnelError> {
        LocalTunnelWorker::poll_once(self)
            .map(|stats| TunnelRuntimeTick {
                accepted_connections: stats.accepted_connections,
                active_connections: stats.active_connections,
                client_to_remote_bytes: stats.client_to_remote_bytes,
                remote_to_client_bytes: stats.remote_to_client_bytes,
            })
            .map_err(|_| TunnelError::SshFailed)
    }
}

impl<A, C> ManagedTunnelWorker for RemoteTunnelWorker<A, C>
where
    A: RemoteForwardChannelAcceptor,
    C: TunnelTargetConnector,
{
    fn poll_once(&mut self) -> Result<TunnelRuntimeTick, TunnelError> {
        RemoteTunnelWorker::poll_once(self)
            .map(|stats| TunnelRuntimeTick {
                accepted_connections: stats.accepted_connections,
                active_connections: stats.active_connections,
                client_to_remote_bytes: stats.client_to_remote_bytes,
                remote_to_client_bytes: stats.remote_to_client_bytes,
            })
            .map_err(|_| TunnelError::SshFailed)
    }
}

#[cfg(test)]
#[derive(Debug, Clone)]
pub struct MemoryTunnelStream {
    read_chunks: VecDeque<Vec<u8>>,
    written: Vec<u8>,
    would_block: bool,
    fail_writes: bool,
    block_writes: usize,
}

#[cfg(test)]
impl MemoryTunnelStream {
    pub fn new() -> Self {
        Self {
            read_chunks: VecDeque::new(),
            written: Vec::new(),
            would_block: false,
            fail_writes: false,
            block_writes: 0,
        }
    }

    pub fn with_read_chunks(read_chunks: Vec<Vec<u8>>) -> Self {
        Self {
            read_chunks: read_chunks.into(),
            written: Vec::new(),
            would_block: false,
            fail_writes: false,
            block_writes: 0,
        }
    }

    pub fn with_nonblocking_read_chunks(read_chunks: Vec<Vec<u8>>) -> Self {
        let mut interleaved = VecDeque::new();
        for chunk in read_chunks {
            interleaved.push_back(chunk);
            interleaved.push_back(Vec::new());
        }
        Self {
            read_chunks: interleaved,
            written: Vec::new(),
            would_block: false,
            fail_writes: false,
            block_writes: 0,
        }
    }

    pub fn would_blocking() -> Self {
        Self {
            read_chunks: VecDeque::new(),
            written: Vec::new(),
            would_block: true,
            fail_writes: false,
            block_writes: 0,
        }
    }

    pub fn write_failing() -> Self {
        Self {
            read_chunks: VecDeque::new(),
            written: Vec::new(),
            would_block: false,
            fail_writes: true,
            block_writes: 0,
        }
    }

    pub fn written_bytes(&self) -> &[u8] {
        &self.written
    }

    pub fn with_first_write_blocked(read_chunks: Vec<Vec<u8>>) -> Self {
        Self {
            read_chunks: read_chunks.into(),
            written: Vec::new(),
            would_block: false,
            fail_writes: false,
            block_writes: 1,
        }
    }
}

#[cfg(test)]
impl Read for MemoryTunnelStream {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if self.would_block {
            return Err(io::Error::from(io::ErrorKind::WouldBlock));
        }
        let Some(chunk) = self.read_chunks.pop_front() else {
            return Ok(0);
        };

        if chunk.is_empty() {
            return Err(io::Error::from(io::ErrorKind::WouldBlock));
        }
        let count = chunk.len().min(buffer.len());
        buffer[..count].copy_from_slice(&chunk[..count]);
        if count < chunk.len() {
            self.read_chunks.push_front(chunk[count..].to_vec());
        }
        Ok(count)
    }
}

#[cfg(test)]
impl Write for MemoryTunnelStream {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        if self.block_writes > 0 {
            self.block_writes -= 1;
            return Err(io::Error::from(io::ErrorKind::WouldBlock));
        }
        if self.fail_writes {
            return Err(io::Error::from(io::ErrorKind::BrokenPipe));
        }
        self.written.extend_from_slice(buffer);
        Ok(buffer.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
impl TunnelStream for MemoryTunnelStream {
    fn shutdown_write(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tunnel_copy_pump_tests {
    use super::{MemoryTunnelStream, TunnelCopyPump, TunnelStream};
    use std::collections::VecDeque;
    use std::io::{self, Read, Write};

    struct PartialWriteStream {
        read_chunks: VecDeque<Vec<u8>>,
        written: Vec<u8>,
        max_write: usize,
        block_next_write: bool,
    }

    impl PartialWriteStream {
        fn block_after_partial_write(max_write: usize) -> Self {
            Self {
                read_chunks: VecDeque::new(),
                written: Vec::new(),
                max_write,
                block_next_write: false,
            }
        }
    }

    impl Read for PartialWriteStream {
        fn read(&mut self, _buffer: &mut [u8]) -> io::Result<usize> {
            match self.read_chunks.pop_front() {
                Some(_) => Ok(0),
                None => Ok(0),
            }
        }
    }

    impl Write for PartialWriteStream {
        fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
            if self.block_next_write {
                self.block_next_write = false;
                return Err(io::Error::from(io::ErrorKind::WouldBlock));
            }
            let bytes = buffer.len().min(self.max_write);
            self.written.extend_from_slice(&buffer[..bytes]);
            if bytes < buffer.len() {
                self.block_next_write = true;
            }
            Ok(bytes)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    impl TunnelStream for PartialWriteStream {
        fn shutdown_write(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn pumps_client_bytes_to_ssh_channel_and_remote_bytes_back() {
        let client = MemoryTunnelStream::with_read_chunks(vec![b"client-query".to_vec()]);
        let channel = MemoryTunnelStream::with_read_chunks(vec![b"remote-reply".to_vec()]);
        let mut pump = TunnelCopyPump::new(client, channel);

        let stats = pump.poll_once().expect("pump once");

        assert_eq!(stats.client_to_remote_bytes, 12);
        assert_eq!(stats.remote_to_client_bytes, 12);
        assert_eq!(pump.client().written_bytes(), b"remote-reply");
        assert_eq!(pump.remote().written_bytes(), b"client-query");
    }

    #[test]
    fn treats_would_block_as_idle_without_closing_streams() {
        let client = MemoryTunnelStream::would_blocking();
        let channel = MemoryTunnelStream::would_blocking();
        let mut pump = TunnelCopyPump::new(client, channel);

        let stats = pump.poll_once().expect("idle pump");

        assert_eq!(stats.client_to_remote_bytes, 0);
        assert_eq!(stats.remote_to_client_bytes, 0);
        assert!(!stats.client_closed);
        assert!(!stats.remote_closed);
    }

    #[test]
    fn keeps_unwritten_bytes_for_the_next_nonblocking_poll() {
        let client = MemoryTunnelStream::with_read_chunks(vec![b"client-query".to_vec()]);
        let channel = PartialWriteStream::block_after_partial_write(4);
        let mut pump = TunnelCopyPump::new(client, channel);

        let first = pump.poll_once().expect("first partial poll");
        assert_eq!(first.client_to_remote_bytes, 4);
        assert_eq!(pump.remote.written, b"clie");

        let second = pump.poll_once().expect("second partial poll");
        assert_eq!(second.client_to_remote_bytes, 4);

        let third = pump.poll_once().expect("third partial poll");
        assert_eq!(third.client_to_remote_bytes, 4);
        assert_eq!(pump.remote.written, b"client-query");
    }

    #[test]
    fn reports_closed_direction_on_eof() {
        let client = MemoryTunnelStream::new();
        let channel = MemoryTunnelStream::with_read_chunks(vec![b"remote-reply".to_vec()]);
        let mut pump = TunnelCopyPump::new(client, channel);

        let stats = pump.poll_once().expect("pump eof");

        assert!(stats.client_closed);
        assert!(!stats.remote_closed);
        assert_eq!(pump.client().written_bytes(), b"remote-reply");
    }

    #[test]
    fn maps_write_failure_to_io_error() {
        let client = MemoryTunnelStream::with_read_chunks(vec![b"client-query".to_vec()]);
        let channel = MemoryTunnelStream::write_failing();
        let mut pump = TunnelCopyPump::new(client, channel);

        let error = pump.poll_once().expect_err("write failure");

        assert_eq!(error.kind(), io::ErrorKind::BrokenPipe);
    }
}

#[cfg(test)]
mod local_tunnel_worker_tests {
    use crate::domain::tunnel::{TunnelKind, TunnelProfile};
    use crate::infrastructure::tunnel::libssh2_channel::{
        normalized_socks_target_host, AcceptedTunnelClient, DynamicSocksPendingClient,
        DynamicSocksTunnelWorker, Libssh2TunnelOpenRequest, LocalTunnelWorker, MemoryTunnelStream,
        RemoteForwardChannelAcceptor, RemoteTunnelWorker, TunnelClientAcceptor,
        TunnelRemoteChannelOpener, TunnelTargetConnector, MAX_TUNNEL_HANDSHAKES_PER_POLL,
        MAX_TUNNEL_HANDSHAKE_AGE,
    };
    use std::{
        collections::VecDeque,
        io,
        time::{Duration, Instant},
    };

    #[test]
    fn accepts_client_opens_direct_tcpip_channel_and_pumps_first_tick() {
        let profile = profile();
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![b"client-query".to_vec()]),
            "127.0.0.1".to_string(),
            51000,
        )]);
        let opener = RecordingRemoteOpener::with_channels(vec![
            MemoryTunnelStream::with_read_chunks(vec![b"remote-reply".to_vec()]),
        ]);
        let mut worker = LocalTunnelWorker::new(profile, acceptor, opener);

        let stats = worker.poll_once().expect("worker poll");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 1);
        assert_eq!(stats.client_to_remote_bytes, 12);
        assert_eq!(stats.remote_to_client_bytes, 12);
        assert_eq!(worker.opener().opened_requests.len(), 1);
        assert_eq!(
            worker.opener().opened_requests[0].remote_host,
            "db.internal"
        );
        assert_eq!(worker.opener().opened_requests[0].remote_port, 5432);
        assert_eq!(worker.opener().opened_requests[0].origin_host, "127.0.0.1");
        assert_eq!(worker.opener().opened_requests[0].origin_port, 51000);
        assert_eq!(worker.opener().keepalive_count, 1);
    }

    #[test]
    fn idle_acceptor_keeps_worker_empty() {
        let acceptor = FakeTunnelAcceptor::new();
        let opener = RecordingRemoteOpener::new();
        let mut worker = LocalTunnelWorker::new(profile(), acceptor, opener);

        let stats = worker.poll_once().expect("idle poll");

        assert_eq!(stats.accepted_connections, 0);
        assert_eq!(stats.active_connections, 0);
        assert!(worker.opener().opened_requests.is_empty());
        assert_eq!(worker.opener().keepalive_count, 1);
    }

    #[test]
    fn removes_connection_after_both_directions_close() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::new(),
            "127.0.0.1".to_string(),
            51000,
        )]);
        let opener = RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]);
        let mut worker = LocalTunnelWorker::new(profile(), acceptor, opener);

        let stats = worker.poll_once().expect("closed poll");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 0);
    }

    #[test]
    fn dynamic_socks_worker_opens_requested_domain_and_writes_success_response() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![vec![
                0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 0x0b, b'd', b'b', b'.', b'i', b'n', b't',
                b'e', b'r', b'n', b'a', b'l', 0x15, 0x38,
            ]]),
            "127.0.0.1".to_string(),
            51001,
        )]);
        let opener = RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]);
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let stats = worker.poll_once().expect("dynamic worker poll");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 0);
        assert_eq!(worker.opener().opened_requests.len(), 1);
        assert_eq!(
            worker.opener().opened_requests[0].remote_host,
            "db.internal"
        );
        assert_eq!(worker.opener().opened_requests[0].remote_port, 5432);
        assert_eq!(worker.opener().opened_requests[0].origin_host, "127.0.0.1");
        assert_eq!(worker.opener().opened_requests[0].origin_port, 51001);
        assert_eq!(worker.opener().keepalive_count, 1);
        assert_eq!(
            worker.completed_client(0).written_bytes(),
            &[0x05, 0x00, 0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        );
    }

    #[test]
    fn dynamic_socks_target_restores_hosts_encoded_to_force_proxy_use() {
        assert_eq!(
            normalized_socks_target_host("127.0.0.1.".to_string()),
            "127.0.0.1"
        );
        assert_eq!(
            normalized_socks_target_host("stacio-ipv4-192-168-1-20-x.invalid".to_string()),
            "192.168.1.20"
        );
        assert_eq!(
            normalized_socks_target_host("stacio-ipv6---1-x.invalid".to_string()),
            "::1"
        );
        assert_eq!(
            normalized_socks_target_host("stacio-host-localhost-x.invalid".to_string()),
            "localhost"
        );
        assert_eq!(
            normalized_socks_target_host("db.internal".to_string()),
            "db.internal"
        );
    }

    #[test]
    fn dynamic_socks_worker_forwards_payload_buffered_after_connect_request() {
        let mut frame = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 0x0b, b'd', b'b', b'.', b'i', b'n', b't',
            b'e', b'r', b'n', b'a', b'l', 0x15, 0x38,
        ];
        frame.extend_from_slice(b"GET / HTTP/1.1\r\n");
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![frame]),
            "127.0.0.1".to_string(),
            51003,
        )]);
        let opener = RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]);
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let stats = worker.poll_once().expect("dynamic worker poll");

        assert_eq!(stats.client_to_remote_bytes, 16);
        assert_eq!(
            worker.completed_remote(0).written_bytes(),
            b"GET / HTTP/1.1\r\n"
        );
    }

    #[test]
    fn dynamic_socks_worker_accepts_large_payload_after_connect_request() {
        let mut frame = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 0x0b, b'd', b'b', b'.', b'i', b'n', b't',
            b'e', b'r', b'n', b'a', b'l', 0x15, 0x38,
        ];
        frame.extend(vec![b'x'; 4 * 1024]);
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![frame]),
            "127.0.0.1".to_string(),
            51007,
        )]);
        let opener = RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]);
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let stats = worker.poll_once().expect("large payload after connect");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.client_to_remote_bytes, 4 * 1024);
        assert_eq!(
            worker.completed_remote(0).written_bytes(),
            vec![b'x'; 4 * 1024]
        );
    }

    #[test]
    fn pending_socks_open_preserves_its_origin_target_and_payload_across_ticks() {
        let client = |value: u8| {
            AcceptedTunnelClient::new(
                MemoryTunnelStream::with_read_chunks(vec![vec![
                    5, 1, 0, 5, 1, 0, 1, 127, 0, 0, 1, 0, value, value,
                ]]),
                "127.0.0.1".into(),
                51000 + u16::from(value),
            )
        };
        let acceptor = FakeTunnelAcceptor::with_clients(vec![client(1), client(2)]);
        let mut opener = RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new(); 2]);
        opener.blocked_attempts = 2;
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);
        worker.poll_once().unwrap();
        worker.poll_once().unwrap();
        worker.poll_once().unwrap();
        let calls: Vec<_> = worker
            .opener()
            .opened_requests
            .iter()
            .map(|r| (r.origin_port, r.remote_port))
            .collect();
        assert_eq!(calls, [(51001, 1), (51001, 1), (51001, 1), (51002, 2)]);
        assert_eq!(worker.completed_remote(0).written_bytes(), &[1]);
        assert_eq!(worker.completed_remote(1).written_bytes(), &[2]);
    }

    #[test]
    fn dynamic_socks_worker_limits_pending_handshakes_per_poll() {
        let request = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0x15, 0x38,
        ];
        let mut worker = DynamicSocksTunnelWorker::new(
            dynamic_profile(),
            FakeTunnelAcceptor::new(),
            RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new(); 9]),
        );
        worker.pending_clients = (0..9)
            .map(|port| {
                DynamicSocksPendingClient::new(AcceptedTunnelClient::new(
                    MemoryTunnelStream::with_read_chunks(vec![request.clone()]),
                    "127.0.0.1".to_string(),
                    51000 + port,
                ))
            })
            .collect();

        worker.poll_once().expect("bounded pending handshake poll");

        assert_eq!(
            worker.opener().opened_requests.len(),
            MAX_TUNNEL_HANDSHAKES_PER_POLL
        );
        assert_eq!(worker.pending_clients.len(), 1);
    }

    #[test]
    fn dynamic_socks_worker_rotates_idle_handshakes_so_later_clients_progress() {
        let request = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0x15, 0x38,
        ];
        let mut worker = DynamicSocksTunnelWorker::new(
            dynamic_profile(),
            FakeTunnelAcceptor::new(),
            RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]),
        );
        for port in 0..8 {
            worker
                .pending_clients
                .push_back(DynamicSocksPendingClient::new(AcceptedTunnelClient::new(
                    MemoryTunnelStream::would_blocking(),
                    "127.0.0.1".to_string(),
                    52000 + port,
                )));
        }
        worker
            .pending_clients
            .push_back(DynamicSocksPendingClient::new(AcceptedTunnelClient::new(
                MemoryTunnelStream::with_read_chunks(vec![request]),
                "127.0.0.1".to_string(),
                52008,
            )));

        worker.poll_once().expect("first pending poll");
        assert!(worker.opener().opened_requests.is_empty());
        worker.poll_once().expect("rotated pending poll");
        assert_eq!(worker.opener().opened_requests.len(), 1);
    }

    #[test]
    fn dynamic_socks_worker_expires_clients_that_never_send_a_handshake() {
        let mut worker = DynamicSocksTunnelWorker::new(
            dynamic_profile(),
            FakeTunnelAcceptor::new(),
            RecordingRemoteOpener::new(),
        );
        let mut pending = DynamicSocksPendingClient::new(AcceptedTunnelClient::new(
            MemoryTunnelStream::would_blocking(),
            "127.0.0.1".to_string(),
            52009,
        ));
        pending.accepted_at = Instant::now() - MAX_TUNNEL_HANDSHAKE_AGE - Duration::from_secs(1);
        worker.pending_clients.push_back(pending);

        let stats = worker.poll_once().expect("expired handshake poll");

        assert_eq!(stats.active_connections, 0);
        assert!(worker.opener().opened_requests.is_empty());
    }

    #[test]
    fn dynamic_socks_worker_accepts_split_hello_and_connect_frames() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_nonblocking_read_chunks(vec![
                vec![0x05, 0x01, 0x00],
                vec![0x05, 0x01, 0x00, 0x01, 192, 168, 1, 10, 0x00, 0x50],
            ]),
            "127.0.0.1".to_string(),
            51004,
        )]);
        let opener = RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]);
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let first_tick = worker.poll_once().expect("hello tick");
        let second_tick = worker.poll_once().expect("connect tick");

        assert_eq!(first_tick.accepted_connections, 1);
        assert_eq!(first_tick.active_connections, 1);
        assert_eq!(second_tick.accepted_connections, 0);
        assert_eq!(
            worker.opener().opened_requests[0].remote_host,
            "192.168.1.10"
        );
        assert_eq!(worker.opener().opened_requests[0].remote_port, 80);
        assert_eq!(
            worker.completed_client(0).written_bytes(),
            &[0x05, 0x00, 0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        );
    }

    #[test]
    fn dynamic_socks_worker_opens_requested_ipv6_target() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![vec![
                0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x04, 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 1, 0x01, 0xbb,
            ]]),
            "127.0.0.1".to_string(),
            51008,
        )]);
        let opener = RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]);
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let stats = worker.poll_once().expect("dynamic ipv6 worker poll");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(worker.opener().opened_requests.len(), 1);
        assert_eq!(
            worker.opener().opened_requests[0].remote_host,
            "2001:db8::1"
        );
        assert_eq!(worker.opener().opened_requests[0].remote_port, 443);
        assert_eq!(
            worker.completed_client(0).written_bytes(),
            &[0x05, 0x00, 0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        );
    }

    #[test]
    fn dynamic_socks_worker_rejects_udp_and_bind_without_opening_channel() {
        for (command, port) in [(0x02, 51009), (0x03, 51010)] {
            let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
                MemoryTunnelStream::with_read_chunks(vec![vec![
                    0x05, 0x01, 0x00, 0x05, command, 0x00, 0x01, 127, 0, 0, 1, 0x00, 0x50,
                ]]),
                "127.0.0.1".to_string(),
                port,
            )]);
            let opener = RecordingRemoteOpener::new();
            let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

            let stats = worker
                .poll_once()
                .expect("unsupported command is client-scoped");

            assert_eq!(stats.accepted_connections, 1);
            assert_eq!(stats.active_connections, 0);
            assert!(worker.opener().opened_requests.is_empty());
            assert_eq!(
                worker.completed_client(0).written_bytes(),
                &[0x05, 0x00, 0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
            );
        }
    }

    #[test]
    fn dynamic_socks_worker_rejects_unsupported_auth_without_opening_channel() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![vec![0x05, 0x01, 0x02]]),
            "127.0.0.1".to_string(),
            51002,
        )]);
        let opener = RecordingRemoteOpener::new();
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let stats = worker.poll_once().expect("dynamic worker auth reject");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 0);
        assert!(worker.opener().opened_requests.is_empty());
        assert_eq!(worker.completed_client(0).written_bytes(), &[0x05, 0xff]);
    }

    #[test]
    fn dynamic_socks_worker_retries_nonblocking_failure_response_instead_of_dropping_client() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_first_write_blocked(vec![vec![0x05, 0x01, 0x02]]),
            "127.0.0.1".to_string(),
            51009,
        )]);
        let mut worker = DynamicSocksTunnelWorker::new(
            dynamic_profile(),
            acceptor,
            RecordingRemoteOpener::new(),
        );

        let first = worker.poll_once().expect("first response attempt");
        assert_eq!(first.active_connections, 1);
        assert!(worker.completed_clients.is_empty());

        worker.poll_once().expect("retry response attempt");
        assert_eq!(worker.completed_clients.len(), 1);
        assert_eq!(worker.completed_client(0).written_bytes(), &[0x05, 0xff]);
    }

    #[test]
    fn dynamic_socks_worker_retries_nonblocking_auth_response_before_opening_channel() {
        let request = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0x15, 0x38,
        ];
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_first_write_blocked(vec![request]),
            "127.0.0.1".to_string(),
            51010,
        )]);
        let mut worker = DynamicSocksTunnelWorker::new(
            dynamic_profile(),
            acceptor,
            RecordingRemoteOpener::with_channels(vec![MemoryTunnelStream::new()]),
        );

        let first = worker.poll_once().expect("first auth response attempt");
        assert_eq!(first.active_connections, 1);
        assert!(worker.opener().opened_requests.is_empty());

        worker.poll_once().expect("retry auth response attempt");
        assert_eq!(worker.opener().opened_requests.len(), 1);
    }

    #[test]
    fn dynamic_socks_worker_drops_client_when_handshake_eofs_before_connect() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![vec![0x05, 0x01, 0x00]]),
            "127.0.0.1".to_string(),
            51006,
        )]);
        let opener = RecordingRemoteOpener::new();
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let stats = worker.poll_once().expect("incomplete eof is client-scoped");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 0);
        assert!(worker.opener().opened_requests.is_empty());
        assert_eq!(worker.completed_client(0).written_bytes(), &[0x05, 0x00]);
    }

    #[test]
    fn dynamic_socks_worker_keeps_listener_running_when_target_open_fails() {
        let acceptor = FakeTunnelAcceptor::with_clients(vec![AcceptedTunnelClient::new(
            MemoryTunnelStream::with_read_chunks(vec![vec![
                0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 0x0b, b'd', b'b', b'.', b'i', b'n', b't',
                b'e', b'r', b'n', b'a', b'l', 0x15, 0x38,
            ]]),
            "127.0.0.1".to_string(),
            51005,
        )]);
        let opener = RecordingRemoteOpener::new();
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let stats = worker.poll_once().expect("target failure is client-scoped");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 0);
        assert_eq!(worker.opener().opened_requests.len(), 1);
        assert_eq!(
            worker.completed_client(0).written_bytes(),
            &[0x05, 0x00, 0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        );
    }

    #[test]
    fn dynamic_socks_worker_keeps_listener_running_when_client_pump_fails() {
        let mut first_request = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 0x0b, b'd', b'b', b'.', b'i', b'n', b't',
            b'e', b'r', b'n', b'a', b'l', 0x15, 0x38,
        ];
        first_request.extend_from_slice(b"GET / HTTP/1.1\r\n");
        let second_request = vec![
            0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, 0x0b, b'd', b'b', b'.', b'i', b'n', b't',
            b'e', b'r', b'n', b'a', b'l', 0x15, 0x39,
        ];
        let acceptor = FakeTunnelAcceptor::with_clients(vec![
            AcceptedTunnelClient::new(
                MemoryTunnelStream::with_read_chunks(vec![first_request]),
                "127.0.0.1".to_string(),
                51011,
            ),
            AcceptedTunnelClient::new(
                MemoryTunnelStream::with_read_chunks(vec![second_request]),
                "127.0.0.1".to_string(),
                51012,
            ),
        ]);
        let opener = RecordingRemoteOpener::with_channels(vec![
            MemoryTunnelStream::write_failing(),
            MemoryTunnelStream::new(),
        ]);
        let mut worker = DynamicSocksTunnelWorker::new(dynamic_profile(), acceptor, opener);

        let first_tick = worker
            .poll_once()
            .expect("a failed client pump must not kill the SOCKS worker");
        let second_tick = worker
            .poll_once()
            .expect("the listener must accept a later client");

        assert_eq!(first_tick.accepted_connections, 1);
        assert_eq!(first_tick.active_connections, 0);
        assert_eq!(second_tick.accepted_connections, 1);
        assert_eq!(worker.opener().opened_requests.len(), 2);
    }

    #[test]
    fn remote_tunnel_worker_accepts_forwarded_channel_connects_local_target_and_pumps() {
        let acceptor =
            FakeRemoteForwardAcceptor::with_channels(vec![MemoryTunnelStream::with_read_chunks(
                vec![b"remote-query".to_vec()],
            )]);
        let connector =
            RecordingTargetConnector::with_targets(vec![MemoryTunnelStream::with_read_chunks(
                vec![b"local-reply".to_vec()],
            )]);
        let mut worker = RemoteTunnelWorker::new(remote_profile(), acceptor, connector);

        let stats = worker.poll_once().expect("remote worker poll");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 1);
        assert_eq!(stats.client_to_remote_bytes, 12);
        assert_eq!(stats.remote_to_client_bytes, 11);
        assert_eq!(worker.acceptor.keepalive_count, 1);
        assert_eq!(
            worker.connector().connect_requests,
            vec![("127.0.0.1".to_string(), 15432)]
        );
    }

    #[test]
    fn pending_reverse_dial_keeps_the_matching_ssh_channel_and_pumps_existing_traffic() {
        let acceptor = FakeRemoteForwardAcceptor::with_channels(vec![
            MemoryTunnelStream::would_blocking(),
            MemoryTunnelStream::with_read_chunks(vec![b"second".to_vec()]),
        ]);
        let connector = RecordingTargetConnector::with_targets(vec![
            MemoryTunnelStream::would_blocking(),
            MemoryTunnelStream::with_read_chunks(vec![b"reply".to_vec()]),
        ]);
        let mut worker = RemoteTunnelWorker::new(remote_profile(), acceptor, connector);
        assert_eq!(worker.poll_once().unwrap().active_connections, 1);
        worker.connector.block_next = true;
        worker.connections[0].enqueue_client_to_remote(b"first");
        let pending = worker.poll_once().unwrap();
        assert_eq!(pending.client_to_remote_bytes, 5);
        assert_eq!(pending.accepted_connections, 1);
        let resumed = worker.poll_once().unwrap();
        assert_eq!(resumed.accepted_connections, 0);
        assert_eq!(resumed.client_to_remote_bytes, 6);
        assert_eq!(resumed.remote_to_client_bytes, 5);
    }

    #[test]
    fn remote_tunnel_worker_keeps_listener_running_when_local_target_connect_fails() {
        let acceptor =
            FakeRemoteForwardAcceptor::with_channels(vec![MemoryTunnelStream::with_read_chunks(
                vec![b"remote-query".to_vec()],
            )]);
        let connector = RecordingTargetConnector::new();
        let mut worker = RemoteTunnelWorker::new(remote_profile(), acceptor, connector);

        let stats = worker
            .poll_once()
            .expect("local target failure is connection-scoped");

        assert_eq!(stats.accepted_connections, 1);
        assert_eq!(stats.active_connections, 0);
        assert_eq!(
            worker.connector().connect_requests,
            vec![("127.0.0.1".to_string(), 15432)]
        );
    }

    fn profile() -> TunnelProfile {
        TunnelProfile {
            id: "tun_worker".to_string(),
            kind: TunnelKind::Local,
            local_host: "127.0.0.1".to_string(),
            local_port: 18080,
            remote_host: "db.internal".to_string(),
            remote_port: 5432,
        }
    }

    fn dynamic_profile() -> TunnelProfile {
        TunnelProfile {
            id: "tun_dynamic".to_string(),
            kind: TunnelKind::Dynamic,
            local_host: "127.0.0.1".to_string(),
            local_port: 1080,
            remote_host: "socks".to_string(),
            remote_port: 1080,
        }
    }

    fn remote_profile() -> TunnelProfile {
        TunnelProfile {
            id: "tun_remote".to_string(),
            kind: TunnelKind::Remote,
            local_host: "127.0.0.1".to_string(),
            local_port: 15432,
            remote_host: "0.0.0.0".to_string(),
            remote_port: 19000,
        }
    }

    struct FakeTunnelAcceptor {
        clients: VecDeque<AcceptedTunnelClient<MemoryTunnelStream>>,
    }

    impl FakeTunnelAcceptor {
        fn new() -> Self {
            Self {
                clients: VecDeque::new(),
            }
        }

        fn with_clients(clients: Vec<AcceptedTunnelClient<MemoryTunnelStream>>) -> Self {
            Self {
                clients: clients.into(),
            }
        }
    }

    impl TunnelClientAcceptor for FakeTunnelAcceptor {
        type Client = MemoryTunnelStream;

        fn accept(&mut self) -> io::Result<Option<AcceptedTunnelClient<Self::Client>>> {
            Ok(self.clients.pop_front())
        }
    }

    struct RecordingRemoteOpener {
        channels: VecDeque<MemoryTunnelStream>,
        opened_requests: Vec<Libssh2TunnelOpenRequest>,
        blocked_attempts: usize,
        keepalive_count: usize,
    }

    impl RecordingRemoteOpener {
        fn new() -> Self {
            Self {
                channels: VecDeque::new(),
                opened_requests: Vec::new(),
                blocked_attempts: 0,
                keepalive_count: 0,
            }
        }

        fn with_channels(channels: Vec<MemoryTunnelStream>) -> Self {
            Self {
                channels: channels.into(),
                opened_requests: Vec::new(),
                blocked_attempts: 0,
                keepalive_count: 0,
            }
        }
    }

    impl TunnelRemoteChannelOpener for RecordingRemoteOpener {
        type Remote = MemoryTunnelStream;

        fn open_channel(&mut self, request: Libssh2TunnelOpenRequest) -> io::Result<Self::Remote> {
            self.opened_requests.push(request);
            if self.blocked_attempts > 0 {
                self.blocked_attempts -= 1;
                return Err(io::Error::from(io::ErrorKind::WouldBlock));
            }
            self.channels
                .pop_front()
                .ok_or_else(|| io::Error::from(io::ErrorKind::NotConnected))
        }

        fn keepalive(&mut self) -> io::Result<()> {
            self.keepalive_count += 1;
            Ok(())
        }
    }

    struct FakeRemoteForwardAcceptor {
        channels: VecDeque<MemoryTunnelStream>,
        keepalive_count: usize,
    }

    impl FakeRemoteForwardAcceptor {
        fn with_channels(channels: Vec<MemoryTunnelStream>) -> Self {
            Self {
                channels: channels.into(),
                keepalive_count: 0,
            }
        }
    }

    impl RemoteForwardChannelAcceptor for FakeRemoteForwardAcceptor {
        type Remote = MemoryTunnelStream;

        fn accept(&mut self) -> io::Result<Option<Self::Remote>> {
            Ok(self.channels.pop_front())
        }

        fn keepalive(&mut self) -> io::Result<()> {
            self.keepalive_count += 1;
            Ok(())
        }
    }

    struct RecordingTargetConnector {
        targets: VecDeque<MemoryTunnelStream>,
        connect_requests: Vec<(String, u16)>,
        block_next: bool,
    }

    impl RecordingTargetConnector {
        fn new() -> Self {
            Self {
                targets: VecDeque::new(),
                connect_requests: Vec::new(),
                block_next: false,
            }
        }

        fn with_targets(targets: Vec<MemoryTunnelStream>) -> Self {
            Self {
                targets: targets.into(),
                connect_requests: Vec::new(),
                block_next: false,
            }
        }
    }

    impl TunnelTargetConnector for RecordingTargetConnector {
        type Target = MemoryTunnelStream;

        fn connect(&mut self, host: &str, port: u16) -> io::Result<Self::Target> {
            self.connect_requests.push((host.to_string(), port));
            if std::mem::take(&mut self.block_next) {
                return Err(io::Error::from(io::ErrorKind::WouldBlock));
            }
            self.targets
                .pop_front()
                .ok_or_else(|| io::Error::from(io::ErrorKind::NotConnected))
        }
    }
}

#[cfg(test)]
mod tcp_acceptor_tests {
    use crate::infrastructure::tunnel::libssh2_channel::TcpTunnelClientAcceptor;
    use crate::infrastructure::tunnel::libssh2_channel::TunnelClientAcceptor;
    use std::io::Write;
    use std::net::{TcpListener, TcpStream};

    #[test]
    fn localhost_accepts_clients_on_every_resolved_address() {
        use std::net::ToSocketAddrs;
        let mut acceptor = TcpTunnelClientAcceptor::bind("localhost", 0).unwrap();
        let port = acceptor.listeners[0].local_addr().unwrap().port();
        let addresses: std::collections::BTreeSet<_> =
            ("localhost", port).to_socket_addrs().unwrap().collect();
        let _clients: Vec<_> = addresses
            .iter()
            .map(|addr| TcpStream::connect(addr).unwrap())
            .collect();
        let origins: std::collections::BTreeSet<_> = (0..addresses.len())
            .map(|_| acceptor.accept().unwrap().unwrap().origin_host)
            .collect();
        assert_eq!(
            origins,
            addresses.iter().map(|addr| addr.ip().to_string()).collect()
        );
    }

    #[test]
    fn accepts_loopback_client_without_blocking_on_empty_queue() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind local listener");
        let address = listener.local_addr().expect("local address");
        let mut acceptor = TcpTunnelClientAcceptor::from_listener(listener).expect("acceptor");

        assert!(acceptor.accept().expect("idle accept").is_none());

        let mut client = TcpStream::connect(address).expect("connect client");
        client.write_all(b"ping").expect("write client payload");
        let accepted = acceptor
            .accept()
            .expect("accept client")
            .expect("accepted client");

        assert_eq!(accepted.origin_host, "127.0.0.1");
        assert!(accepted.origin_port > 0);
    }
}

#[cfg(test)]
mod libssh2_opener_tests {
    use crate::infrastructure::tunnel::libssh2_channel::{
        Libssh2DirectTcpIpOpener, Libssh2TunnelOpenRequest,
    };

    #[test]
    fn direct_tcpip_opener_is_debug_redacted() {
        let request = Libssh2TunnelOpenRequest {
            remote_host: "db.internal".to_string(),
            remote_port: 5432,
            origin_host: "127.0.0.1".to_string(),
            origin_port: 51000,
        };
        let opener = Libssh2DirectTcpIpOpener::new_for_testing();

        assert!(!format!("{request:?}").contains("ssh "));
        assert_eq!(opener.opened_count(), 0);
    }
}

#[cfg(test)]
mod libssh2_tunnel_tests {
    use crate::domain::tunnel::{TunnelError, TunnelKind, TunnelProfile};
    use crate::infrastructure::tunnel::libssh2_channel::{
        Libssh2RemoteForwardListenRequest, Libssh2TunnelAdapter, Libssh2TunnelOpenRequest,
    };
    use crate::services::tunnel_service::TunnelChannel;
    use std::net::TcpListener;

    fn profile(kind: TunnelKind) -> TunnelProfile {
        TunnelProfile {
            id: "tun_libssh2".to_string(),
            kind,
            local_host: "127.0.0.1".to_string(),
            local_port: 18080,
            remote_host: "db.internal".to_string(),
            remote_port: 5432,
        }
    }

    #[test]
    fn builds_local_forward_direct_tcpip_request_without_system_command() {
        let request = Libssh2TunnelOpenRequest::from_profile(&profile(TunnelKind::Local))
            .expect("local request");

        assert_eq!(request.remote_host, "db.internal");
        assert_eq!(request.remote_port, 5432);
        assert_eq!(request.origin_host, "127.0.0.1");
        assert_eq!(request.origin_port, 18080);
        assert!(!format!("{request:?}").contains("ssh "));
        assert!(!format!("{request:?}").contains("scp "));
        assert!(!format!("{request:?}").contains("sftp "));
    }

    #[test]
    fn builds_remote_forward_listen_request_without_system_command() {
        let request = Libssh2RemoteForwardListenRequest::from_profile(&profile(TunnelKind::Remote))
            .expect("remote request");

        assert_eq!(request.bind_host, "db.internal");
        assert_eq!(request.bind_port, 5432);
        assert_eq!(request.target_host, "127.0.0.1");
        assert_eq!(request.target_port, 18080);
        assert!(!format!("{request:?}").contains("ssh "));
        assert!(!format!("{request:?}").contains("scp "));
        assert!(!format!("{request:?}").contains("sftp "));
    }

    #[test]
    fn adapter_preflights_local_port_before_opening_ssh_channel() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fixture port");
        let mut tunnel = profile(TunnelKind::Local);
        tunnel.local_port = listener.local_addr().expect("fixture address").port();
        let adapter = Libssh2TunnelAdapter::new();

        let error = adapter.start(&tunnel).expect_err("port in use");

        assert_eq!(error, TunnelError::LocalPortInUse);
    }
}

use core::net::SocketAddr;
use core::num::NonZeroU16;
use core::time::Duration;
#[cfg(target_os = "macos")]
use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
use std::sync::Arc;

use ironrdp_connector::connection_activation::ConnectionActivationState;
use ironrdp_connector::{ConnectionResult, ConnectorResult};
use ironrdp_core::WriteBuf;
use ironrdp_displaycontrol::client::DisplayControlClient;
use ironrdp_displaycontrol::pdu::MonitorLayoutEntry;
#[cfg(all(windows, feature = "dvc-com-plugin"))]
use ironrdp_dvc::DvcProcessor as _;
use ironrdp_echo::client::EchoClient;
use ironrdp_graphics::image_processing::PixelFormat;
use ironrdp_graphics::pointer::DecodedPointer;
use ironrdp_pdu::geometry::InclusiveRectangle;
use ironrdp_pdu::input::MousePdu;
use ironrdp_pdu::input::fast_path::FastPathInputEvent;
use ironrdp_pdu::input::mouse::PointerFlags;
#[cfg(any(feature = "dvc-pipe-proxy", all(windows, feature = "dvc-com-plugin")))]
use ironrdp_pdu::pdu_other_err;
use ironrdp_pdu::rdp::autodetect::AutoDetectRequest;
use ironrdp_pdu::rdp::client_info::{CompressionType as WireCompression, PerformanceFlags};
use ironrdp_session::image::DecodedImage;
use ironrdp_session::{
    ActiveStageBuilder, ActiveStageOutput, GracefulDisconnectReason, SessionResult, fast_path,
};
use ironrdp_svc::SvcMessage;
use ironrdp_tokio::reqwest::ReqwestNetworkClient;
use ironrdp_tokio::{FramedWrite, single_sequence_step_read, split_tokio_framed};
use smallvec::SmallVec;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
#[cfg(any(feature = "clipboard", all(windows, feature = "dvc-com-plugin")))]
use tracing::error;
#[cfg(feature = "clipboard")]
use tracing::warn;
use tracing::{debug, info, trace};

#[cfg(feature = "clipboard")]
use crate::config::ClipboardType;
#[cfg(feature = "clipboard")]
use ironrdp_cliprdr::backend::{ClipboardMessage, CliprdrBackendFactory};
#[cfg(all(windows, feature = "dvc-com-plugin"))]
use ironrdp_dvc_com_plugin::load_dvc_plugin;
#[cfg(feature = "dvc-pipe-proxy")]
use ironrdp_dvc_pipe_proxy::DvcNamedPipeProxy;
#[cfg(feature = "sound")]
use ironrdp_rdpsnd_native::cpal;

use crate::config::{Config, RDCleanPathConfig, Transport};

// ── Public event types ────────────────────────────────────────────────────────

#[derive(Debug)]
pub enum RdpOutputEvent {
    Image {
        /// Tightly packed BGRA8888 bytes for one dirty desktop rectangle.
        buffer: Vec<u8>,
        x: u16,
        y: u16,
        width: NonZeroU16,
        height: NonZeroU16,
        desktop_width: NonZeroU16,
        desktop_height: NonZeroU16,
    },
    ConnectionFailure(ironrdp_connector::ConnectorError),
    PointerDefault,
    PointerHidden,
    PointerPosition {
        x: u16,
        y: u16,
    },
    PointerBitmap(Arc<DecodedPointer>),
    NetworkCharacteristics {
        base_rtt_ms: Option<u32>,
        bandwidth_kbps: Option<u32>,
        average_rtt_ms: u32,
    },
    Terminated(SessionResult<GracefulDisconnectReason>),
}

pub fn network_characteristics_output(request: AutoDetectRequest) -> Option<RdpOutputEvent> {
    match request {
        AutoDetectRequest::NetworkCharacteristicsResult {
            base_rtt_ms,
            bandwidth_kbps,
            average_rtt_ms,
            ..
        } => Some(RdpOutputEvent::NetworkCharacteristics {
            base_rtt_ms,
            bandwidth_kbps,
            average_rtt_ms,
        }),
        _ => None,
    }
}

/// A device update runs on the connection loop, which owns the RDPDR channel.
#[cfg(feature = "rdpdr")]
pub trait DriveUpdate: std::fmt::Debug + Send {
    fn apply(self: Box<Self>, channel: &mut ironrdp_rdpdr::Rdpdr) -> Vec<SvcMessage>;
}

#[derive(Debug)]
pub enum RdpInputEvent {
    #[cfg(feature = "rdpdr")]
    DriveUpdate(Box<dyn DriveUpdate>),
    Resize {
        width: u16,
        height: u16,
        scale_factor: u32,
        /// Physical display size in millimetres (width, height).
        physical_size: Option<(u32, u32)>,
    },
    FastPath(SmallVec<[FastPathInputEvent; 2]>),
    /// Apply a transport-level graphics profile. The active RDP connection is
    /// re-established because color depth and performance flags are negotiated
    /// during connection setup, not mutable Display Control properties.
    GraphicsProfile {
        color_depth: u32,
        performance_flags: PerformanceFlags,
    },
    Close,
    #[cfg(feature = "clipboard")]
    Clipboard(ClipboardMessage),
    SendDvcMessages {
        channel_id: u32,
        messages: Vec<SvcMessage>,
    },
    #[cfg(feature = "usb")]
    Usb(ironrdp_rdpeusb_native::UrbdrcEvent),
}

/// A duplicated descriptor for the real TCP transport. Keeping a duplicate
/// lets the active session sample kernel RTT after the stream has been wrapped
/// in TLS without coupling the monitor to a particular TLS implementation.
#[derive(Debug)]
struct TcpRttSampler {
    #[cfg(target_os = "macos")]
    socket: OwnedFd,
}

impl TcpRttSampler {
    #[cfg(target_os = "macos")]
    fn duplicate(stream: &TcpStream) -> Option<Self> {
        // SAFETY: `dup` receives a live TCP descriptor owned by `stream` and,
        // on success, returns a new independently owned descriptor.
        let descriptor = unsafe { libc::dup(stream.as_raw_fd()) };
        if descriptor < 0 {
            return None;
        }
        // SAFETY: successful `dup` transfers ownership of the new descriptor.
        let socket = unsafe { OwnedFd::from_raw_fd(descriptor) };
        Some(Self { socket })
    }

    #[cfg(not(target_os = "macos"))]
    fn duplicate(_stream: &TcpStream) -> Option<Self> {
        None
    }

    #[cfg(target_os = "macos")]
    fn average_rtt_ms(&self) -> Option<u32> {
        // SAFETY: both pointers refer to initialized, correctly sized storage;
        // getsockopt writes at most `length` bytes into `info`.
        let mut info: libc::tcp_connection_info = unsafe { core::mem::zeroed() };
        let mut length = libc::socklen_t::try_from(size_of_val(&info)).ok()?;
        let status = unsafe {
            libc::getsockopt(
                self.socket.as_raw_fd(),
                libc::IPPROTO_TCP,
                libc::TCP_CONNECTION_INFO,
                core::ptr::addr_of_mut!(info).cast(),
                core::ptr::addr_of_mut!(length),
            )
        };
        if status != 0 || usize::try_from(length).ok()? < size_of_val(&info) {
            return None;
        }
        (info.tcpi_srtt > 0).then_some(info.tcpi_srtt)
    }

    #[cfg(not(target_os = "macos"))]
    fn average_rtt_ms(&self) -> Option<u32> {
        None
    }
}

// ── RdpClient ─────────────────────────────────────────────────────────────────

pub struct RdpClient {
    config: Config,
    output_event_sender: mpsc::Sender<RdpOutputEvent>,
    input_event_sender: mpsc::UnboundedSender<RdpInputEvent>,
    input_event_receiver: mpsc::UnboundedReceiver<RdpInputEvent>,
    usb_channel_activity: tokio::sync::watch::Sender<usize>,
}

impl RdpClient {
    pub fn new(config: Config, output_event_sender: mpsc::Sender<RdpOutputEvent>) -> Self {
        let (input_event_sender, input_event_receiver) = mpsc::unbounded_channel();
        let (usb_channel_activity, _) = tokio::sync::watch::channel(0);
        Self {
            config,
            output_event_sender,
            input_event_sender,
            input_event_receiver,
            usb_channel_activity,
        }
    }

    /// Return a clone of the input-event sender for injecting keyboard, mouse, and clipboard
    /// events from the GUI thread.
    pub fn input_sender(&self) -> mpsc::UnboundedSender<RdpInputEvent> {
        self.input_event_sender.clone()
    }

    pub async fn run(mut self) {
        // ── Clipboard initialisation (compile-time gated) ─────────────────────
        //
        // On Windows the WinClipboard object must outlive the entire connection loop, so we
        // keep it alive via `_win_clipboard`.  On non-Windows a StubClipboard backend is used
        // and its ownership can be released immediately after the factory is extracted.
        #[cfg(all(windows, feature = "clipboard"))]
        #[expect(
            clippy::collection_is_never_read,
            reason = "binding owns the Windows clipboard so it stays alive for the connection's lifetime"
        )]
        let _win_clipboard;

        #[cfg(feature = "clipboard")]
        let cliprdr_factory: Option<Box<dyn CliprdrBackendFactory + Send>>;

        #[cfg(feature = "clipboard")]
        {
            match self.config.channels.clipboard {
                ClipboardType::Disable => {
                    cliprdr_factory = None;
                    #[cfg(windows)]
                    {
                        _win_clipboard = None;
                    }
                }
                ClipboardType::External => {
                    cliprdr_factory = None;
                    #[cfg(windows)]
                    {
                        _win_clipboard = None;
                    }
                }
                ClipboardType::Stub => {
                    use ironrdp_cliprdr_native::StubClipboard;
                    let stub = StubClipboard::new();
                    cliprdr_factory = Some(stub.backend_factory());
                    #[cfg(windows)]
                    {
                        _win_clipboard = None;
                    }
                }
                ClipboardType::Enable => {
                    #[cfg(windows)]
                    {
                        use crate::clipboard::ClientClipboardMessageProxy;
                        use ironrdp_cliprdr_native::WinClipboard;
                        match WinClipboard::new(ClientClipboardMessageProxy::new(
                            self.input_event_sender.clone(),
                        )) {
                            Ok(win_cb) => {
                                cliprdr_factory = Some(win_cb.backend_factory());
                                _win_clipboard = Some(win_cb);
                            }
                            Err(e) => {
                                let _ = self
                                    .output_event_sender
                                    .send(RdpOutputEvent::ConnectionFailure(
                                        ironrdp_connector::custom_err!(
                                            "Windows clipboard initialization",
                                            e
                                        ),
                                    ))
                                    .await;
                                return;
                            }
                        }
                    }

                    #[cfg(not(windows))]
                    {
                        use ironrdp_cliprdr_native::StubClipboard;
                        let stub = StubClipboard::new();
                        cliprdr_factory = Some(stub.backend_factory());
                    }
                }
            }
        }

        // Resolve the per-connection cliprdr factory reference once.  `Option<&dyn …>` is `Copy`,
        // so it can be threaded into every connect attempt across reconnects.
        #[cfg(feature = "clipboard")]
        let cliprdr_factory: CliprdrFactoryRef<'_> = cliprdr_factory.as_deref();
        #[cfg(not(feature = "clipboard"))]
        let cliprdr_factory: CliprdrFactoryRef<'_> = core::marker::PhantomData;

        // ── Connection + session loop ─────────────────────────────────────────
        loop {
            let (connection_result, framed, tcp_rtt_sampler) = match &self.config.transport {
                Transport::Direct => {
                    // Close can arrive before the input event loop exists. Dropping
                    // the output receiver must also cancel TCP, TLS and NLA work.
                    let result = tokio::select! {
                        biased;
                        _ = self.output_event_sender.closed() => return,
                        result = connect_direct(
                            &self.config,
                            &self.input_event_sender,
                            cliprdr_factory,
                            #[cfg(feature = "usb")]
                            &self.usb_channel_activity,
                        ) => result,
                    };
                    match result {
                        Ok(r) => r,
                        Err(e) => {
                            let _ = self
                                .output_event_sender
                                .send(RdpOutputEvent::ConnectionFailure(e))
                                .await;
                            break;
                        }
                    }
                }

                #[cfg(feature = "gateway")]
                Transport::Gateway(gw) => {
                    match connect_gateway(
                        &self.config,
                        gw,
                        &self.input_event_sender,
                        cliprdr_factory,
                        #[cfg(feature = "usb")]
                        &self.usb_channel_activity,
                    )
                    .await
                    {
                        Ok(r) => r,
                        Err(e) => {
                            let _ = self
                                .output_event_sender
                                .send(RdpOutputEvent::ConnectionFailure(e))
                                .await;
                            break;
                        }
                    }
                }

                Transport::RDCleanPath(rdcp) => {
                    match connect_rdcleanpath_transport(
                        &self.config,
                        rdcp,
                        &self.input_event_sender,
                        cliprdr_factory,
                        #[cfg(feature = "usb")]
                        &self.usb_channel_activity,
                    )
                    .await
                    {
                        Ok(r) => r,
                        Err(e) => {
                            let _ = self
                                .output_event_sender
                                .send(RdpOutputEvent::ConnectionFailure(e))
                                .await;
                            break;
                        }
                    }
                }
            };

            let session = active_session(
                framed,
                connection_result,
                &self.output_event_sender,
                &mut self.input_event_receiver,
                self.config.fake_events_interval,
                tcp_rtt_sampler,
                {
                    #[cfg(feature = "usb")]
                    {
                        self.config.live_usb.is_some() || self.config.usb.is_enabled()
                    }
                    #[cfg(not(feature = "usb"))]
                    {
                        false
                    }
                },
                self.usb_channel_activity.subscribe(),
            );
            tokio::pin!(session);
            let result = tokio::select! {
                result = &mut session => result,
                _ = self.output_event_sender.closed() => {
                    // Allow the queued Close event to send a graceful disconnect,
                    // but don't keep the transport (or its forward) for a silent peer.
                    let _ = tokio::time::timeout(Duration::from_millis(250), session).await;
                    return;
                }
            };
            match result {
                Ok(RdpControlFlow::ReconnectWithGraphicsProfile {
                    color_depth,
                    performance_flags,
                }) => {
                    if let Some(bitmap) = self.config.connector.bitmap.as_mut() {
                        bitmap.color_depth = color_depth;
                    }
                    self.config.connector.performance_flags = performance_flags;
                }
                Ok(RdpControlFlow::TerminatedGracefully(reason)) => {
                    let _ = self
                        .output_event_sender
                        .send(RdpOutputEvent::Terminated(Ok(reason)))
                        .await;
                    break;
                }
                Err(e) => {
                    let _ = self
                        .output_event_sender
                        .send(RdpOutputEvent::Terminated(Err(e)))
                        .await;
                    break;
                }
            }
        }
    }
}

// ── Connector builder ─────────────────────────────────────────────────────────

/// Reference to the cliprdr backend factory threaded into the connect helpers.
///
/// Collapses to a zero-sized placeholder when the `clipboard` feature is disabled, so the
/// connect-helper signatures don't need `#[cfg]` on this parameter.
#[cfg(feature = "clipboard")]
type CliprdrFactoryRef<'a> = Option<&'a (dyn CliprdrBackendFactory + Send)>;
#[cfg(not(feature = "clipboard"))]
type CliprdrFactoryRef<'a> = core::marker::PhantomData<&'a ()>;

/// Build a fully wired [`ironrdp_connector::ClientConnector`] with all feature-gated channels attached.
///
/// This helper is used by all transport paths. The cliprdr backend is (re)built here, per
/// connection, from `cliprdr_factory`.
fn build_connector(
    config: &Config,
    client_addr: SocketAddr,
    input_sender: &mpsc::UnboundedSender<RdpInputEvent>,
    cliprdr_factory: CliprdrFactoryRef<'_>,
    #[cfg(feature = "usb")] usb_channel_activity: &tokio::sync::watch::Sender<usize>,
) -> ironrdp_connector::ClientConnector {
    // `input_sender` is only consumed by the optional DVC wirings below, and `cliprdr_factory`
    // only by the optional CLIPRDR attachment; discard them explicitly when those are compiled out.
    #[cfg(not(any(feature = "dvc-pipe-proxy", all(windows, feature = "dvc-com-plugin"))))]
    let _ = input_sender;
    #[cfg(not(feature = "clipboard"))]
    let _ = cliprdr_factory;

    let mut drdynvc = ironrdp_dvc::DrdynvcClient::new()
        .with_dynamic_channel(DisplayControlClient::new(|_| Ok(Vec::new())))
        .with_dynamic_channel(EchoClient::new());

    #[cfg(feature = "usb")]
    if config.live_usb.is_some() || config.usb.is_enabled() {
        let sender = input_sender.clone();
        let sink: ironrdp_rdpeusb_native::UrbdrcEventSink = Arc::new(move |event| {
            let _ = sender.send(RdpInputEvent::Usb(event));
        });
        let (listener, channels) = match &config.live_usb {
            Some(live) => {
                let (listener, channels) = live.listener(sink);
                (listener, Some(channels))
            }
            None => (
                ironrdp_rdpeusb_native::urbdrc_listener(config.usb.clone(), sink),
                None,
            ),
        };
        drdynvc.attach_listener(crate::usb::Listener::new(
            listener,
            usb_channel_activity.clone(),
            channels,
        ));
    }

    // Attach DVC pipe proxies.
    #[cfg(feature = "dvc-pipe-proxy")]
    for proxy in &config.dvc_pipe_proxies {
        let channel_name = proxy.channel_name.clone();
        let pipe_name = proxy.pipe_name.clone();
        trace!(%channel_name, %pipe_name, "Creating DVC pipe proxy");
        let sender = input_sender.clone();
        drdynvc = drdynvc.with_dynamic_channel(DvcNamedPipeProxy::new(
            &channel_name,
            &pipe_name,
            move |channel_id, messages| {
                sender
                    .send(RdpInputEvent::SendDvcMessages {
                        channel_id,
                        messages,
                    })
                    .map_err(|_| pdu_other_err!("send DVC messages to the event loop"))?;
                Ok(())
            },
        ));
    }

    // Load DVC COM plugins (Windows + dvc-com-plugin feature).
    #[cfg(all(windows, feature = "dvc-com-plugin"))]
    {
        for plugin_path in &config.dvc_plugins {
            info!(dll = %plugin_path.display(), "Loading DVC COM plugin");
            let sender_clone = input_sender.clone();
            match load_dvc_plugin(plugin_path, move || {
                let sender = sender_clone.clone();
                Box::new(move |channel_id, messages| {
                    sender
                        .send(RdpInputEvent::SendDvcMessages {
                            channel_id,
                            messages,
                        })
                        .map_err(|_| pdu_other_err!("send COM DVC messages to the event loop"))?;
                    Ok(())
                })
            }) {
                Ok(channels) => {
                    for channel in channels {
                        info!(channel_name = %channel.channel_name(), "Registered COM DVC channel");
                        drdynvc = drdynvc.with_dynamic_channel(channel);
                    }
                }
                Err(e) => {
                    error!(dll = %plugin_path.display(), error = %e, "Failed to load DVC COM plugin");
                }
            }
        }
    }

    // Attach user-defined DVC channels from the extension registry.
    for attach_dvc in &config.extensions.dvc_channels {
        attach_dvc(&mut drdynvc, &config.properties);
    }

    // Clone the connector config so we can apply runtime overrides before handing it to the
    // connector.  We want to set `enable_audio_playback` consistently with `channels.sound`.
    let mut connector_config = config.connector.clone();

    // If sound is disabled at runtime (or the feature is off) ensure the connector doesn't
    // advertise audio support, which would confuse the server.
    #[cfg(not(feature = "sound"))]
    {
        connector_config.enable_audio_playback = false;
    }
    #[cfg(feature = "sound")]
    if !config.channels.sound {
        connector_config.enable_audio_playback = false;
    }

    // Honor the runtime QOI/QOIZ codec toggles. Both codecs are compiled in and advertised by
    // default, but can be disabled at runtime; when disabled we drop them from the advertised
    // bitmap codec list so the server won't negotiate them.
    #[cfg(any(feature = "qoi", feature = "qoiz"))]
    if let Some(bitmap) = connector_config.bitmap.as_mut() {
        use ironrdp_pdu::rdp::capability_sets::CodecProperty;

        bitmap.codecs.0.retain(|codec| match codec.property {
            #[cfg(feature = "qoi")]
            CodecProperty::Qoi => config.channels.qoi,
            #[cfg(feature = "qoiz")]
            CodecProperty::QoiZ => config.channels.qoiz,
            _ => true,
        });
    }

    let mut connector = ironrdp_connector::ClientConnector::new(connector_config, client_addr)
        .with_static_channel(drdynvc);

    // Attach RDPSND (audio).
    #[cfg(feature = "sound")]
    if config.channels.sound {
        connector = connector.with_static_channel(ironrdp_rdpsnd::client::Rdpsnd::new(Box::new(
            cpal::RdpsndBackend::new(),
        )));
    }

    // Attach RDPDR (device redirection).
    #[cfg(feature = "rdpdr")]
    if config.channels.rdpdr.enabled {
        #[cfg_attr(
            not(feature = "smartcard"),
            expect(
                unused_mut,
                reason = "rdpdr_channel is only reassigned when the smartcard feature is enabled"
            )
        )]
        let mut rdpdr_channel = ironrdp_rdpdr::Rdpdr::new(
            Box::new(ironrdp_rdpdr::NoopRdpdrBackend),
            "IronRDP".to_owned(),
        );
        #[cfg(feature = "smartcard")]
        if config.channels.rdpdr.smartcard {
            rdpdr_channel = rdpdr_channel.with_smartcard(0);
        }
        connector = connector.with_static_channel(rdpdr_channel);
    }

    // Attach CLIPRDR (clipboard redirection). The backend is built fresh per connection.
    #[cfg(feature = "clipboard")]
    if let Some(factory) = cliprdr_factory {
        let backend = factory.build_cliprdr_backend();
        connector.attach_static_channel(ironrdp_cliprdr::Cliprdr::new(backend));
    }

    // Attach user-defined static channels from the extension registry.
    for attach_sc in &config.extensions.static_channels {
        attach_sc(&mut connector, &config.properties);
    }

    connector
}

// ── Transport-specific connect helpers ────────────────────────────────────────

trait AsyncReadWrite: AsyncRead + AsyncWrite {}
impl<T> AsyncReadWrite for T where T: AsyncRead + AsyncWrite {}
type UpgradedFramed = ironrdp_tokio::TokioFramed<Box<dyn AsyncReadWrite + Unpin + Send + Sync>>;

/// Direct TCP → TLS connection (no gateway).
async fn connect_direct(
    config: &Config,
    input_sender: &mpsc::UnboundedSender<RdpInputEvent>,
    cliprdr_factory: CliprdrFactoryRef<'_>,
    #[cfg(feature = "usb")] usb_channel_activity: &tokio::sync::watch::Sender<usize>,
) -> ConnectorResult<(ConnectionResult, UpgradedFramed, Option<TcpRttSampler>)> {
    let is_ssh_tunneled = config.loopback_route.is_some();
    let dest = if let Some(route) = &config.loopback_route {
        let port = route().map_err(|e| ironrdp_connector::custom_err!("SSH desktop tunnel", e))?;
        format!("127.0.0.1:{port}")
    } else {
        config.destination.to_string()
    };
    let stream = TcpStream::connect(&dest).await.map_err(|e| {
        let context = if is_ssh_tunneled {
            "SSH desktop tunnel TCP connect"
        } else {
            "TCP connect"
        };
        ironrdp_connector::custom_err!(context, e)
    })?;
    let client_addr = stream
        .local_addr()
        .map_err(|e| ironrdp_connector::custom_err!("get socket local address", e))?;
    // The loopback socket only measures the local forwarding hop. The RDP
    // server's AutoDetect results remain available for end-to-end quality data.
    let tcp_rtt_sampler = tcp_rtt_sampler_for_route(&stream, is_ssh_tunneled);
    let framed = ironrdp_tokio::TokioFramed::new(stream);

    let connector = build_connector(
        config,
        client_addr,
        input_sender,
        cliprdr_factory,
        #[cfg(feature = "usb")]
        usb_channel_activity,
    );

    let handshake = tls_handshake_and_finalize(framed, connector, config);
    let (connection_result, framed) = if config.loopback_route.is_some() {
        match tokio::time::timeout(Duration::from_secs(15), handshake).await {
            Ok(Ok(result)) => result,
            Ok(Err(error)) => {
                return Err(ironrdp_connector::custom_err!(
                    "SSH desktop tunnel RDP handshake",
                    error
                ));
            }
            Err(error) => {
                return Err(ironrdp_connector::custom_err!(
                    "RDP handshake through SSH timed out",
                    error
                ));
            }
        }
    } else {
        handshake.await?
    };
    Ok((connection_result, framed, tcp_rtt_sampler))
}

fn tcp_rtt_sampler_for_route(stream: &TcpStream, is_ssh_tunneled: bool) -> Option<TcpRttSampler> {
    if is_ssh_tunneled {
        None
    } else {
        TcpRttSampler::duplicate(stream)
    }
}

/// RDS gateway TCP → gateway auth → TLS connection.
#[cfg(feature = "gateway")]
async fn connect_gateway(
    config: &Config,
    gw: &crate::config::GatewayConfig,
    input_sender: &mpsc::UnboundedSender<RdpInputEvent>,
    cliprdr_factory: CliprdrFactoryRef<'_>,
    #[cfg(feature = "usb")] usb_channel_activity: &tokio::sync::watch::Sender<usize>,
) -> ConnectorResult<(ConnectionResult, UpgradedFramed, Option<TcpRttSampler>)> {
    use ironrdp_mstsgu::GwConnectTarget;

    // Build the GwConnectTarget.  `server` is the RDP target derived from `config.destination`.
    // TODO: preserve the destination port; ironrdp-mstsgu may currently hard-code 3389.
    let gw_target = GwConnectTarget {
        gw_endpoint: gw.endpoint.clone(),
        gw_user: gw.username.clone(),
        gw_pass: gw.password.clone(),
        server: config.destination.name().to_owned(),
    };

    let (gw_stream, client_addr) =
        ironrdp_mstsgu::GwClient::connect(&gw_target, &config.connector.client_name)
            .await
            .map_err(|e| ironrdp_connector::custom_err!("GW connect", e))?;

    let framed = ironrdp_tokio::TokioFramed::new(gw_stream);

    let connector = build_connector(
        config,
        client_addr,
        input_sender,
        cliprdr_factory,
        #[cfg(feature = "usb")]
        usb_channel_activity,
    );

    let (connection_result, framed) = tls_handshake_and_finalize(framed, connector, config).await?;
    Ok((connection_result, framed, None))
}

/// RDCleanPath WebSocket → RDCleanPath handshake connection.
async fn connect_rdcleanpath_transport(
    config: &Config,
    rdcp: &RDCleanPathConfig,
    input_sender: &mpsc::UnboundedSender<RdpInputEvent>,
    cliprdr_factory: CliprdrFactoryRef<'_>,
    #[cfg(feature = "usb")] usb_channel_activity: &tokio::sync::watch::Sender<usize>,
) -> ConnectorResult<(ConnectionResult, UpgradedFramed, Option<TcpRttSampler>)> {
    let hostname = rdcp
        .url
        .host_str()
        .ok_or_else(|| ironrdp_connector::general_err!("host missing from the URL"))?;
    let port = rdcp.url.port_or_known_default().unwrap_or(443);

    let socket = TcpStream::connect((hostname, port))
        .await
        .map_err(|e| ironrdp_connector::custom_err!("TCP connect", e))?;
    let tcp_rtt_sampler = TcpRttSampler::duplicate(&socket);
    socket
        .set_nodelay(true)
        .map_err(|e| ironrdp_connector::custom_err!("set TCP_NODELAY", e))?;
    let client_addr = socket
        .local_addr()
        .map_err(|e| ironrdp_connector::custom_err!("get socket local address", e))?;

    let (ws, _) = tokio_tungstenite::client_async_tls(rdcp.url.as_str(), socket)
        .await
        .map_err(|e| ironrdp_connector::custom_err!("WS connect", e))?;
    let ws = crate::ws::websocket_compat(ws);
    let mut framed = ironrdp_tokio::TokioFramed::new(ws);

    let mut connector = build_connector(
        config,
        client_addr,
        input_sender,
        cliprdr_factory,
        #[cfg(feature = "usb")]
        usb_channel_activity,
    );

    let destination = config.destination.to_string();
    let (upgraded, server_public_key) = rdcleanpath_handshake(
        &mut framed,
        &mut connector,
        destination,
        rdcp.auth_token.clone(),
        None,
    )
    .await?;

    let connection_result = ironrdp_tokio::connect_finalize(
        upgraded,
        connector,
        &mut framed,
        &mut ReqwestNetworkClient::new(),
        (&config.destination).into(),
        server_public_key,
        config.kerberos_config.clone(),
    )
    .await?;

    let (ws, leftover_bytes) = framed.into_inner();
    let erased_stream: Box<dyn AsyncReadWrite + Unpin + Send + Sync> = Box::new(ws);
    let upgraded_framed =
        ironrdp_tokio::TokioFramed::new_with_leftover(erased_stream, leftover_bytes);

    Ok((connection_result, upgraded_framed, tcp_rtt_sampler))
}

// ── Shared TLS handshake ──────────────────────────────────────────────────────

#[cfg(feature = "rustls")]
pub use ironrdp_tls::TlsFailure;

async fn tls_handshake_and_finalize<S>(
    mut framed: ironrdp_tokio::TokioFramed<S>,
    mut connector: ironrdp_connector::ClientConnector,
    config: &Config,
) -> ConnectorResult<(ConnectionResult, UpgradedFramed)>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + Sync + 'static,
{
    let should_upgrade = ironrdp_tokio::connect_begin(&mut framed, &mut connector).await?;

    debug!("TLS upgrade");

    let (initial_stream, leftover_bytes) = framed.into_inner();

    #[cfg(feature = "rustls")]
    let (tls_stream, tls_cert) = ironrdp_tls::upgrade_with_pin(
        initial_stream,
        config.destination.name(),
        config.ignore_certificate,
        config.certificate_pin,
    )
    .await
    .map_err(|e| ironrdp_connector::custom_err!("TLS upgrade", TlsFailure::from_io(&e)))?;
    #[cfg(not(feature = "rustls"))]
    let (tls_stream, tls_cert) = ironrdp_tls::upgrade(
        initial_stream,
        config.destination.name(),
        config.ignore_certificate,
    )
    .await
    .map_err(|e| ironrdp_connector::custom_err!("TLS upgrade", e))?;

    let upgraded = ironrdp_tokio::mark_as_upgraded(should_upgrade, &mut connector);

    let erased_stream: Box<dyn AsyncReadWrite + Unpin + Send + Sync> = Box::new(tls_stream);
    let mut upgraded_framed =
        ironrdp_tokio::TokioFramed::new_with_leftover(erased_stream, leftover_bytes);

    let server_public_key = ironrdp_tls::extract_tls_server_public_key(&tls_cert)
        .ok_or_else(|| ironrdp_connector::general_err!("unable to extract tls server public key"))?
        .to_owned();

    let connection_result = ironrdp_tokio::connect_finalize(
        upgraded,
        connector,
        &mut upgraded_framed,
        &mut ReqwestNetworkClient::new(),
        (&config.destination).into(),
        server_public_key,
        config.kerberos_config.clone(),
    )
    .await?;

    Ok((connection_result, upgraded_framed))
}

// ── RDCleanPath handshake ─────────────────────────────────────────────────────

async fn rdcleanpath_handshake<S>(
    framed: &mut ironrdp_tokio::Framed<S>,
    connector: &mut ironrdp_connector::ClientConnector,
    destination: String,
    proxy_auth_token: String,
    pcb: Option<String>,
) -> ConnectorResult<(ironrdp_tokio::Upgraded, Vec<u8>)>
where
    S: ironrdp_tokio::FramedRead + FramedWrite,
{
    use ironrdp_connector::Sequence as _;
    use x509_cert::der::Decode as _;

    #[derive(Clone, Copy, Debug)]
    struct RDCleanPathHint;
    const RDCLEANPATH_HINT: RDCleanPathHint = RDCleanPathHint;

    impl ironrdp_pdu::PduHint for RDCleanPathHint {
        fn find_size(&self, bytes: &[u8]) -> ironrdp_core::DecodeResult<Option<(bool, usize)>> {
            match ironrdp_rdcleanpath::RDCleanPathPdu::detect(bytes) {
                ironrdp_rdcleanpath::DetectionResult::Detected { total_length, .. } => {
                    Ok(Some((true, total_length)))
                }
                ironrdp_rdcleanpath::DetectionResult::NotEnoughBytes => Ok(None),
                ironrdp_rdcleanpath::DetectionResult::Failed => Err(ironrdp_core::other_err!(
                    "RDCleanPathHint",
                    "detection failed"
                )),
            }
        }
    }

    let mut buf = WriteBuf::new();
    info!("Begin RDCleanPath connection procedure");

    // Send X224 + RDCleanPath request.
    {
        let ironrdp_connector::ClientConnectorState::ConnectionInitiationSendRequest =
            connector.state
        else {
            return Err(ironrdp_connector::general_err!(
                "invalid connector state (send request)"
            ));
        };
        debug_assert!(connector.next_pdu_hint().is_none());
        let written = connector.step_no_input(&mut buf)?;
        let x224_pdu_len = written.size().expect("written size");
        debug_assert_eq!(x224_pdu_len, buf.filled_len());
        let x224_pdu = buf.filled().to_vec();

        let rdcleanpath_req = ironrdp_rdcleanpath::RDCleanPathPdu::new_request(
            x224_pdu,
            destination,
            proxy_auth_token,
            pcb,
        )
        .map_err(|e| ironrdp_connector::custom_err!("new RDCleanPath request", e))?;
        debug!(message = ?rdcleanpath_req, "Send RDCleanPath request");
        let rdcleanpath_req = rdcleanpath_req
            .to_der()
            .map_err(|e| ironrdp_connector::custom_err!("RDCleanPath request encode", e))?;
        framed
            .write_all(&rdcleanpath_req)
            .await
            .map_err(|e| ironrdp_connector::custom_err!("couldn't write RDCleanPath request", e))?;
    }

    // Read RDCleanPath response.
    {
        let rdcleanpath_res = framed
            .read_by_hint(&RDCLEANPATH_HINT)
            .await
            .map_err(|e| ironrdp_connector::custom_err!("read RDCleanPath response", e))?;
        let rdcleanpath_res = ironrdp_rdcleanpath::RDCleanPathPdu::from_der(&rdcleanpath_res)
            .map_err(|e| ironrdp_connector::custom_err!("RDCleanPath response decode", e))?;
        debug!(message = ?rdcleanpath_res, "Received RDCleanPath PDU");

        let (x224_connection_response, server_cert_chain) = match rdcleanpath_res
            .into_enum()
            .map_err(|e| ironrdp_connector::custom_err!("invalid RDCleanPath PDU", e))?
        {
            ironrdp_rdcleanpath::RDCleanPath::Request { .. } => {
                return Err(ironrdp_connector::general_err!(
                    "received unexpected RDCleanPath type (request)"
                ));
            }
            ironrdp_rdcleanpath::RDCleanPath::Response {
                x224_connection_response,
                server_cert_chain,
                server_addr: _,
            } => (x224_connection_response, server_cert_chain),
            ironrdp_rdcleanpath::RDCleanPath::GeneralErr(error) => {
                return Err(ironrdp_connector::custom_err!(
                    "received RDCleanPath error",
                    error
                ));
            }
            ironrdp_rdcleanpath::RDCleanPath::NegotiationErr {
                x224_connection_response,
            } => {
                if let Ok(x224_confirm) = ironrdp_core::decode::<
                    ironrdp_pdu::x224::X224<ironrdp_pdu::nego::ConnectionConfirm>,
                >(&x224_connection_response)
                {
                    if let ironrdp_pdu::nego::ConnectionConfirm::Failure { code } = x224_confirm.0 {
                        let negotiation_failure = ironrdp_connector::NegotiationFailure::from(code);
                        return Err(ironrdp_connector::ConnectorError::new(
                            "RDP negotiation failed",
                            ironrdp_connector::ConnectorErrorKind::Negotiation(negotiation_failure),
                        ));
                    }
                }
                return Err(ironrdp_connector::general_err!(
                    "received RDCleanPath negotiation error"
                ));
            }
        };

        let ironrdp_connector::ClientConnectorState::ConnectionInitiationWaitConfirm { .. } =
            connector.state
        else {
            return Err(ironrdp_connector::general_err!(
                "invalid connector state (wait confirm)"
            ));
        };
        debug_assert!(connector.next_pdu_hint().is_some());

        buf.clear();
        let written = connector.step(x224_connection_response.as_bytes(), &mut buf)?;
        debug_assert!(written.is_nothing());

        let server_cert = server_cert_chain.into_iter().next().ok_or_else(|| {
            ironrdp_connector::general_err!("server cert chain missing from rdcleanpath response")
        })?;

        let cert = x509_cert::Certificate::from_der(server_cert.as_bytes())
            .map_err(|e| ironrdp_connector::custom_err!("server cert decode", e))?;

        let server_public_key = cert
            .tbs_certificate
            .subject_public_key_info
            .subject_public_key
            .as_bytes()
            .ok_or_else(|| {
                ironrdp_connector::general_err!("subject public key BIT STRING is not aligned")
            })?
            .to_owned();

        let should_upgrade = ironrdp_tokio::skip_connect_begin(connector);
        let upgraded = ironrdp_tokio::mark_as_upgraded(should_upgrade, connector);

        Ok((upgraded, server_public_key))
    }
}

// ── Active session ────────────────────────────────────────────────────────────

struct GraphicsProfile {
    color_depth: u32,
    performance_flags: PerformanceFlags,
}

#[derive(Default)]
struct DeferredGraphicsProfile {
    pending: Option<GraphicsProfile>,
}

impl DeferredGraphicsProfile {
    fn request(
        &mut self,
        profile: GraphicsProfile,
        usb_device_active: bool,
    ) -> Option<GraphicsProfile> {
        self.pending = None;
        if usb_device_active {
            self.pending = Some(profile);
            None
        } else {
            Some(profile)
        }
    }

    fn is_pending(&self) -> bool {
        self.pending.is_some()
    }

    fn take_when_idle(&mut self, usb_device_active: bool) -> Option<GraphicsProfile> {
        if usb_device_active {
            None
        } else {
            self.pending.take()
        }
    }
}

struct DesktopResize {
    width: u32,
    height: u32,
    scale_factor: u32,
    physical_size: Option<(u32, u32)>,
}

enum RdpControlFlow {
    ReconnectWithGraphicsProfile {
        color_depth: u32,
        performance_flags: PerformanceFlags,
    },
    TerminatedGracefully(GracefulDisconnectReason),
}

struct BgraImageRegion {
    buffer: Vec<u8>,
    x: u16,
    y: u16,
    width: NonZeroU16,
    height: NonZeroU16,
}

fn bgra_image_region(
    rgba: &[u8],
    desktop_width: u16,
    desktop_height: u16,
    region: &InclusiveRectangle,
) -> Option<BgraImageRegion> {
    if desktop_width == 0
        || desktop_height == 0
        || region.left > region.right
        || region.top > region.bottom
        || region.right >= desktop_width
        || region.bottom >= desktop_height
    {
        return None;
    }

    let desktop_stride = usize::from(desktop_width).checked_mul(4)?;
    let expected_desktop_bytes = desktop_stride.checked_mul(usize::from(desktop_height))?;
    if rgba.len() != expected_desktop_bytes {
        return None;
    }

    let width = region.right.checked_sub(region.left)?.checked_add(1)?;
    let height = region.bottom.checked_sub(region.top)?.checked_add(1)?;
    let width_non_zero = NonZeroU16::new(width)?;
    let height_non_zero = NonZeroU16::new(height)?;
    let row_bytes = usize::from(width).checked_mul(4)?;
    let byte_count = row_bytes.checked_mul(usize::from(height))?;
    let mut buffer = Vec::with_capacity(byte_count);

    for row in region.top..=region.bottom {
        let row_start = usize::from(row)
            .checked_mul(desktop_stride)?
            .checked_add(usize::from(region.left).checked_mul(4)?)?;
        let row_end = row_start.checked_add(row_bytes)?;
        for pixel in rgba.get(row_start..row_end)?.chunks_exact(4) {
            // DecodedImage is RgbA32 while AppKit consumes little-endian BGRA.
            // The desktop surface is opaque; its alpha byte is padding in practice.
            buffer.extend_from_slice(&[pixel[2], pixel[1], pixel[0], 0xFF]);
        }
    }

    Some(BgraImageRegion {
        buffer,
        x: region.left,
        y: region.top,
        width: width_non_zero,
        height: height_non_zero,
    })
}

fn merge_dirty_region(
    pending: &mut Option<InclusiveRectangle>,
    region: InclusiveRectangle,
    desktop_width: u16,
    desktop_height: u16,
) {
    if region.left > region.right
        || region.top > region.bottom
        || region.right >= desktop_width
        || region.bottom >= desktop_height
    {
        return;
    }

    if let Some(existing) = pending.as_mut() {
        existing.left = existing.left.min(region.left);
        existing.top = existing.top.min(region.top);
        existing.right = existing.right.max(region.right);
        existing.bottom = existing.bottom.max(region.bottom);
    } else {
        *pending = Some(region);
    }
}

fn try_flush_pending_image(
    pending: &mut Option<InclusiveRectangle>,
    image: &DecodedImage,
    output_event_sender: &mpsc::Sender<RdpOutputEvent>,
) -> SessionResult<()> {
    let Some(region) = pending.as_ref() else {
        return Ok(());
    };
    let permit = match output_event_sender.try_reserve() {
        Ok(permit) => permit,
        Err(mpsc::error::TrySendError::Full(_)) => return Ok(()),
        Err(mpsc::error::TrySendError::Closed(_)) => {
            return Err(ironrdp_session::general_err!(
                "output event receiver is closed"
            ));
        }
    };

    let desktop_width = NonZeroU16::new(image.width())
        .ok_or_else(|| ironrdp_session::general_err!("width is zero"))?;
    let desktop_height = NonZeroU16::new(image.height())
        .ok_or_else(|| ironrdp_session::general_err!("height is zero"))?;
    let patch = bgra_image_region(image.data(), image.width(), image.height(), region)
        .ok_or_else(|| ironrdp_session::general_err!("invalid graphics update region"))?;

    permit.send(RdpOutputEvent::Image {
        buffer: patch.buffer,
        x: patch.x,
        y: patch.y,
        width: patch.width,
        height: patch.height,
        desktop_width,
        desktop_height,
    });
    *pending = None;
    Ok(())
}

// The client advertises bulk compression at login. Windows can use it again
// immediately after Display Control reactivates the desktop. Without a decoder
// IronRDP passes the compressed bytes straight to the bitmap parser.
fn reactivated_fast_path(
    io_channel_id: u16,
    user_channel_id: u16,
    share_id: u32,
    enable_server_pointer: bool,
    pointer_software_rendering: bool,
    compression: Option<WireCompression>,
) -> SessionResult<fast_path::Processor> {
    use ironrdp_bulk::{BulkCompressor, CompressionType};

    let bulk_decompressor = compression
        .map(|mode| {
            BulkCompressor::new(match mode {
                WireCompression::K8 => CompressionType::Rdp4,
                WireCompression::K64 => CompressionType::Rdp5,
                WireCompression::Rdp6 => CompressionType::Rdp6,
                WireCompression::Rdp61 => CompressionType::Rdp61,
            })
        })
        .transpose()
        .map_err(|err| ironrdp_session::custom_err!("RDP bulk compression", err))?;
    Ok(fast_path::ProcessorBuilder {
        io_channel_id,
        user_channel_id,
        share_id,
        enable_server_pointer,
        pointer_software_rendering,
        bulk_decompressor,
    }
    .build())
}

async fn active_session(
    framed: UpgradedFramed,
    connection_result: ConnectionResult,
    output_event_sender: &mpsc::Sender<RdpOutputEvent>,
    input_event_receiver: &mut mpsc::UnboundedReceiver<RdpInputEvent>,
    fake_events_interval: Option<Duration>,
    tcp_rtt_sampler: Option<TcpRttSampler>,
    usb_enabled: bool,
    mut usb_channel_activity: tokio::sync::watch::Receiver<usize>,
) -> SessionResult<RdpControlFlow> {
    let (mut reader, mut writer) = split_tokio_framed(framed);
    let desktop_size = connection_result.desktop_size;
    let mut image = DecodedImage::new(PixelFormat::RgbA32, desktop_size.width, desktop_size.height);

    // We retain the factory to drive the Deactivation-Reactivation Sequence locally.
    let activation_factory = connection_result.activation_factory;

    let mut active_stage = ActiveStageBuilder {
        static_channels: connection_result.static_channels,
        user_channel_id: connection_result.user_channel_id,
        io_channel_id: connection_result.io_channel_id,
        message_channel_id: connection_result.message_channel_id,
        share_id: connection_result.share_id,
        compression_type: connection_result.compression_type,
        enable_server_pointer: connection_result.enable_server_pointer,
        pointer_software_rendering: connection_result.pointer_software_rendering,
    }
    .build();

    // Timer interval for driving clipboard lock timeouts.
    let mut cleanup_interval = tokio::time::interval(Duration::from_secs(5));
    let mut tcp_rtt_interval = tcp_rtt_sampler.as_ref().map(|_| {
        tokio::time::interval_at(
            tokio::time::Instant::now() + Duration::from_secs(10),
            Duration::from_secs(10),
        )
    });
    let mut pending_dirty_region: Option<InclusiveRectangle> = None;
    let mut pending_resize: Option<DesktopResize> = None;
    let mut has_graphics = false;
    let mut deferred_graphics_profile = DeferredGraphicsProfile::default();

    // Anti-idle: track the time of the last real input and the last known mouse position so we can
    // synthesize a no-op mouse move when the session has been idle for too long. Default to the
    // middle of the screen so a synthetic move before any real input doesn't snap the pointer to a
    // corner.
    let mut last_input = tokio::time::Instant::now();
    let mut last_mouse_pos = (desktop_size.width / 2, desktop_size.height / 2);
    let mut fake_events_interval = fake_events_interval
        .map(|interval| tokio::time::interval(core::cmp::max(interval, Duration::from_secs(1))));

    let disconnect_reason = 'outer: loop {
        let outputs = tokio::select! {
            _ = usb_channel_activity.changed(), if deferred_graphics_profile.is_pending() => {
                let active_devices = *usb_channel_activity.borrow_and_update();
                if let Some(profile) = deferred_graphics_profile.take_when_idle(active_devices > 0) {
                    return Ok(RdpControlFlow::ReconnectWithGraphicsProfile {
                        color_depth: profile.color_depth,
                        performance_flags: profile.performance_flags,
                    });
                }
                Vec::new()
            }
            frame = reader.read_pdu() => {
                let (action, payload) = frame.map_err(|e| ironrdp_session::custom_err!("read frame", e))?;
                trace!(?action, frame_length = payload.len(), "Frame received");
                active_stage.process(&mut image, action, &payload)?
            }
            input_event = input_event_receiver.recv() => {
                let input_event = input_event.ok_or_else(|| ironrdp_session::general_err!("GUI is stopped"))?;

                last_input = tokio::time::Instant::now();

                match input_event {
                    RdpInputEvent::Resize { width, height, scale_factor, physical_size } => {
                        trace!(width, height, "Resize event");
                        let width = u32::from(width);
                        let height = u32::from(height);
                        let (width, height) = MonitorLayoutEntry::adjust_display_size(width, height);
                        // AppKit may send a Retina size during NLA. Keep only the
                        // latest size. Reconnecting here tears down Windows logon.
                        pending_resize = Some(DesktopResize { width, height, scale_factor, physical_size });
                        Vec::new()
                    }
                    RdpInputEvent::FastPath(events) => {
                        trace!(?events);
                        for event in &events {
                            if let FastPathInputEvent::MouseEvent(mouse) = event {
                                last_mouse_pos = (mouse.x_position, mouse.y_position);
                            }
                        }
                        active_stage.process_fastpath_input(&mut image, &events)?
                    }
                    RdpInputEvent::GraphicsProfile { color_depth, performance_flags } => {
                        let profile = match deferred_graphics_profile.request(
                            GraphicsProfile { color_depth, performance_flags },
                            usb_enabled && *usb_channel_activity.borrow() > 0,
                        ) {
                            Some(profile) => profile,
                            None => {
                                debug!(
                                    "Deferring RDP graphics profile until redirected USB device channels close"
                                );
                                continue;
                            }
                        };
                        return Ok(RdpControlFlow::ReconnectWithGraphicsProfile {
                            color_depth: profile.color_depth,
                            performance_flags: profile.performance_flags,
                        });
                    }
                    RdpInputEvent::Close => {
                        active_stage.graceful_shutdown()?
                    }
                    #[cfg(feature = "clipboard")]
                    RdpInputEvent::Clipboard(event) => {
                        if let Some(cliprdr_client) = active_stage.get_svc_processor_mut::<ironrdp_cliprdr::CliprdrClient>() {
                            if let Some(svc_messages) = match event {
                                ClipboardMessage::SendInitiateCopy(formats) => {
                                    Some(cliprdr_client.initiate_copy(&formats)
                                        .map_err(|e| ironrdp_session::custom_err!("CLIPRDR", e))?)
                                }
                                ClipboardMessage::SendInitiateFileCopy(files) => {
                                    Some(cliprdr_client.initiate_file_copy(files)
                                        .map_err(|e| ironrdp_session::custom_err!("CLIPRDR", e))?)
                                }
                                ClipboardMessage::SendFormatData(response) => {
                                    Some(cliprdr_client.submit_format_data(response)
                                        .map_err(|e| ironrdp_session::custom_err!("CLIPRDR", e))?)
                                }
                                ClipboardMessage::SendInitiatePaste(format) => {
                                    Some(cliprdr_client.initiate_paste(format)
                                        .map_err(|e| ironrdp_session::custom_err!("CLIPRDR", e))?)
                                }
                                ClipboardMessage::SendFileContentsRequest(request) => {
                                    Some(cliprdr_client.request_file_contents(request)
                                        .map_err(|e| ironrdp_session::custom_err!("CLIPRDR", e))?)
                                }
                                ClipboardMessage::SendFileContentsResponse(response) => {
                                    Some(cliprdr_client.submit_file_contents(response)
                                        .map_err(|e| ironrdp_session::custom_err!("CLIPRDR", e))?)
                                }
                                ClipboardMessage::Error(e) => {
                                    error!("Clipboard backend error: {}", e);
                                    None
                                }
                            } {
                                let frame = active_stage.process_svc_processor_messages(svc_messages)?;
                                vec![ActiveStageOutput::ResponseFrame(frame)]
                            } else {
                                Vec::new()
                            }
                        } else {
                            warn!("Clipboard event received, but Cliprdr is not available");
                            Vec::new()
                        }
                    }
                    RdpInputEvent::SendDvcMessages { channel_id, messages } => {
                        trace!(channel_id, ?messages, "Send DVC messages");
                        let frame = active_stage.encode_dvc_messages(messages)?;
                        vec![ActiveStageOutput::ResponseFrame(frame)]
                    }
                    #[cfg(feature = "rdpdr")]
                    RdpInputEvent::DriveUpdate(change) => {
                        use ironrdp_rdpdr::Rdpdr;
                        let Some(channel) = active_stage.get_svc_processor_mut::<Rdpdr>() else { continue };
                        let messages = change.apply(channel);
                        if messages.is_empty() { continue; }
                        let frame = active_stage.process_svc_processor_messages(
                            ironrdp_svc::SvcProcessorMessages::<Rdpdr>::new(messages),
                        )?;
                        vec![ActiveStageOutput::ResponseFrame(frame)]
                    }
                    #[cfg(feature = "usb")]
                    RdpInputEvent::Usb(event) => {
                        if let Some((frame, announcement)) = crate::usb::process(&mut active_stage, event)? {
                            writer.write_all(&frame).await
                                .map_err(|e| ironrdp_session::custom_err!("write USB frame", e))?;
                            if let Some(announcement) = announcement {
                                announcement.sent();
                            }
                        }
                        Vec::new()
                    }
                }
            }
            // Retry the coalesced patch as soon as Swift frees a slot. Nothing to
            // poll on a static desktop, and no 16 ms delay on a fast display.
            _ = output_event_sender.reserve(), if pending_dirty_region.is_some() => Vec::new(),
            _ = async {
                match tcp_rtt_interval.as_mut() {
                    Some(interval) => interval.tick().await,
                    None => core::future::pending::<tokio::time::Instant>().await,
                }
            } => {
                if let Some(average_rtt_ms) = tcp_rtt_sampler
                    .as_ref()
                    .and_then(TcpRttSampler::average_rtt_ms)
                {
                    let _ = output_event_sender.try_send(RdpOutputEvent::NetworkCharacteristics {
                        base_rtt_ms: None,
                        bandwidth_kbps: None,
                        average_rtt_ms,
                    });
                }
                Vec::new()
            }
            _ = cleanup_interval.tick() => {
                // Drive clipboard lock timeout cleanup.
                #[cfg(feature = "clipboard")]
                if let Some(cliprdr_client) = active_stage.get_svc_processor_mut::<ironrdp_cliprdr::CliprdrClient>() {
                    match cliprdr_client.drive_timeouts() {
                        Ok(svc_messages) => {
                            let frame = active_stage.process_svc_processor_messages(svc_messages)?;
                            if !frame.is_empty() {
                                vec![ActiveStageOutput::ResponseFrame(frame)]
                            } else {
                                Vec::new()
                            }
                        }
                        Err(e) => {
                            warn!(error = %e, "Clipboard timeout cleanup failed");
                            Vec::new()
                        }
                    }
                } else {
                    Vec::new()
                }
                #[cfg(not(feature = "clipboard"))]
                Vec::new()
            }
            _ = async { match fake_events_interval.as_mut() {
                Some(interval) => interval.tick().await,
                None => core::future::pending().await,
            }} => {
                // Anti-idle: synthesize a no-op mouse move if the session has been idle for at least
                // the configured interval, keeping the connection alive without user interaction.
                if last_input.elapsed() >= fake_events_interval.as_ref().map_or(Duration::MAX, |i| i.period()) {
                    last_input = tokio::time::Instant::now();
                    let mut events = SmallVec::<[FastPathInputEvent; 2]>::new();
                    events.push(FastPathInputEvent::MouseEvent(MousePdu {
                        flags: PointerFlags::MOVE,
                        number_of_wheel_rotation_units: 0,
                        x_position: last_mouse_pos.0,
                        y_position: last_mouse_pos.1,
                    }));
                    active_stage.process_fastpath_input(&mut image, &events)?
                } else {
                    Vec::new()
                }
            }
        };

        for out in outputs {
            match out {
                ActiveStageOutput::ResponseFrame(frame) => writer
                    .write_all(&frame)
                    .await
                    .map_err(|e| ironrdp_session::custom_err!("write response", e))?,
                ActiveStageOutput::GraphicsUpdate(region) => {
                    has_graphics = true;
                    merge_dirty_region(
                        &mut pending_dirty_region,
                        region,
                        image.width(),
                        image.height(),
                    );
                }
                ActiveStageOutput::PointerDefault => {
                    output_event_sender
                        .send(RdpOutputEvent::PointerDefault)
                        .await
                        .map_err(|e| ironrdp_session::custom_err!("output_event_sender", e))?;
                }
                ActiveStageOutput::PointerHidden => {
                    output_event_sender
                        .send(RdpOutputEvent::PointerHidden)
                        .await
                        .map_err(|e| ironrdp_session::custom_err!("output_event_sender", e))?;
                }
                ActiveStageOutput::PointerPosition { x, y } => {
                    output_event_sender
                        .send(RdpOutputEvent::PointerPosition { x, y })
                        .await
                        .map_err(|e| ironrdp_session::custom_err!("output_event_sender", e))?;
                }
                ActiveStageOutput::PointerBitmap(pointer) => {
                    output_event_sender
                        .send(RdpOutputEvent::PointerBitmap(pointer))
                        .await
                        .map_err(|e| ironrdp_session::custom_err!("output_event_sender", e))?;
                }
                ActiveStageOutput::DeactivateAll => {
                    // Deactivation-Reactivation Sequence:
                    // https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpbcgr/dfc234ce-481a-4674-9a5d-2a7bafb14432
                    debug!("Executing Deactivation-Reactivation Sequence");
                    let mut connection_activation = activation_factory.create();
                    let mut buf = WriteBuf::new();
                    'activation_seq: loop {
                        let written = single_sequence_step_read(
                            &mut reader,
                            &mut connection_activation,
                            &mut buf,
                        )
                        .await
                        .map_err(|e| {
                            ironrdp_session::custom_err!(
                                "read deactivation-reactivation sequence step",
                                e
                            )
                        })?;
                        if written.size().is_some() {
                            writer.write_all(buf.filled()).await.map_err(|e| {
                                ironrdp_session::custom_err!(
                                    "write deactivation-reactivation sequence step",
                                    e
                                )
                            })?;
                        }
                        if let ConnectionActivationState::Finalized {
                            desktop_size,
                            share_id,
                            enable_server_pointer,
                            pointer_software_rendering,
                        } = connection_activation.connection_activation_state()
                        {
                            debug!(
                                ?desktop_size,
                                "Deactivation-Reactivation Sequence completed"
                            );
                            image = DecodedImage::new(
                                PixelFormat::RgbA32,
                                desktop_size.width,
                                desktop_size.height,
                            );
                            // Do not present the zero-filled allocation as a new
                            // desktop while the display driver is starting up.
                            pending_dirty_region = None;
                            has_graphics = false;
                            active_stage.set_fastpath_processor(reactivated_fast_path(
                                connection_activation.io_channel_id(),
                                connection_activation.user_channel_id(),
                                share_id,
                                enable_server_pointer,
                                pointer_software_rendering,
                                connection_result.compression_type,
                            )?);
                            active_stage.set_share_id(share_id);
                            active_stage.set_enable_server_pointer(enable_server_pointer);
                            break 'activation_seq;
                        }
                    }
                }
                ActiveStageOutput::MultitransportRequest(pdu) => {
                    debug!(
                        request_id = pdu.request_id,
                        requested_protocol = ?pdu.requested_protocol,
                        "Multitransport request received (UDP transport not implemented)"
                    );
                }
                ActiveStageOutput::AutoDetect(request) => {
                    if let Some(event) = network_characteristics_output(request) {
                        output_event_sender
                            .send(event)
                            .await
                            .map_err(|e| ironrdp_session::custom_err!("output_event_sender", e))?;
                    }
                }
                ActiveStageOutput::Terminate(reason) => break 'outer reason,
            }
        }

        // A DVC id alone does not mean the server has sent its capabilities.
        // Without Display Control, keep the original, locally scaled desktop.
        if has_graphics
            && pending_resize.is_some()
            && active_stage
                .get_dvc::<DisplayControlClient>()
                .filter(|dvc| dvc.channel_id().is_some())
                .and_then(|dvc| dvc.channel_processor_downcast_ref::<DisplayControlClient>())
                .is_some_and(DisplayControlClient::ready)
        {
            if let Some(size) = pending_resize.take() {
                let current = (u32::from(image.width()), u32::from(image.height()));
                if current != (size.width, size.height) {
                    if let Some(frame) = active_stage.encode_resize(
                        size.width,
                        size.height,
                        Some(size.scale_factor),
                        size.physical_size,
                    ) {
                        writer
                            .write_all(&frame?)
                            .await
                            .map_err(|e| ironrdp_session::custom_err!("write display layout", e))?;
                    }
                }
            }
        }

        // Image delivery is latest-only. If Swift is busy, dirty rectangles
        // are unioned while `DecodedImage` keeps the authoritative desktop;
        // the next available slot is reconstructed from that latest image, so
        // dropping intermediate patches cannot leave permanent holes.
        try_flush_pending_image(&mut pending_dirty_region, &image, output_event_sender)?;
    };

    Ok(RdpControlFlow::TerminatedGracefully(disconnect_reason))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::TcpListener;

    #[test]
    fn reactivated_fast_path_decodes_compressed_desktop() {
        use ironrdp_bulk::{BulkCompressor, CompressionType};
        use ironrdp_core::encode_vec;
        use ironrdp_pdu::bitmap::{BitmapData, BitmapUpdateData, Compression};
        use ironrdp_pdu::fast_path::{
            EncryptionFlags, FastPathHeader, FastPathUpdatePdu, Fragmentation, UpdateCode,
        };
        use ironrdp_pdu::rdp::headers::CompressionFlags;

        let rectangle = InclusiveRectangle {
            left: 0,
            top: 0,
            right: 15,
            bottom: 15,
        };
        let pixels = [61, 41, 22, 255].repeat(16 * 16);
        let bitmap = encode_vec(&BitmapUpdateData {
            rectangles: vec![BitmapData {
                rectangle: rectangle.clone(),
                width: 16,
                height: 16,
                bits_per_pixel: 32,
                compression_flags: Compression::empty(),
                compressed_data_header: None,
                bitmap_data: &pixels,
            }],
        })
        .unwrap();
        let mut encoder = BulkCompressor::new(CompressionType::Rdp5).unwrap();
        let (len, flags) = encoder.compress(&bitmap).unwrap();
        let flags = CompressionFlags::from_bits_truncate(flags as u8);
        assert!(flags.contains(CompressionFlags::COMPRESSED));
        let update = encode_vec(&FastPathUpdatePdu {
            fragmentation: Fragmentation::Single,
            update_code: UpdateCode::Bitmap,
            compression_flags: Some(flags),
            compression_type: Some(WireCompression::K64),
            data: encoder.compressed_data(len),
        })
        .unwrap();
        let mut packet =
            encode_vec(&FastPathHeader::new(EncryptionFlags::empty(), update.len())).unwrap();
        packet.extend(update);
        let mut image = DecodedImage::new(PixelFormat::RgbA32, 16, 16);
        let mut processor =
            reactivated_fast_path(1003, 1001, 1, true, false, Some(WireCompression::K64)).unwrap();
        let updates = processor
            .process(&mut image, &packet, &mut WriteBuf::new())
            .unwrap();
        assert!(
            matches!(updates.as_slice(), [fast_path::UpdateKind::Region(region)] if region == &rectangle)
        );
        assert_eq!(&image.data()[..3], &[22, 41, 61]);
    }

    #[test]
    fn graphics_profile_waits_for_redirected_usb_devices_to_close() {
        let mut deferred = DeferredGraphicsProfile::default();
        assert!(
            deferred
                .request(
                    GraphicsProfile {
                        color_depth: 16,
                        performance_flags: PerformanceFlags::empty(),
                    },
                    true,
                )
                .is_none()
        );
        assert!(deferred.is_pending());
        assert!(deferred.take_when_idle(true).is_none());

        // Keep only the newest adaptive profile while a USB device is active.
        assert!(
            deferred
                .request(
                    GraphicsProfile {
                        color_depth: 24,
                        performance_flags: PerformanceFlags::empty(),
                    },
                    true,
                )
                .is_none()
        );
        let profile = deferred.take_when_idle(false).expect("USB channel closed");
        assert_eq!(profile.color_depth, 24);
        assert!(!deferred.is_pending());
    }

    #[test]
    fn graphics_profile_applies_immediately_when_no_usb_device_is_active() {
        let mut deferred = DeferredGraphicsProfile::default();
        let profile = deferred
            .request(
                GraphicsProfile {
                    color_depth: 16,
                    performance_flags: PerformanceFlags::empty(),
                },
                false,
            )
            .expect("no redirected USB device to protect");
        assert_eq!(profile.color_depth, 16);
        assert!(!deferred.is_pending());
    }

    #[test]
    fn dirty_region_conversion_uses_bgra_order_and_tight_rows() {
        let rgba = [
            1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, // row 0
            13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, // row 1
        ];
        let region = InclusiveRectangle {
            left: 1,
            top: 0,
            right: 2,
            bottom: 1,
        };

        let patch = bgra_image_region(&rgba, 3, 2, &region).expect("valid patch");

        assert_eq!((patch.x, patch.y), (1, 0));
        assert_eq!((patch.width.get(), patch.height.get()), (2, 2));
        assert_eq!(
            patch.buffer,
            vec![
                7, 6, 5, 255, 11, 10, 9, 255, 19, 18, 17, 255, 23, 22, 21, 255
            ]
        );
    }

    #[test]
    fn dirty_region_conversion_rejects_out_of_bounds_geometry() {
        let rgba = vec![0; 2 * 2 * 4];
        let region = InclusiveRectangle {
            left: 1,
            top: 0,
            right: 2,
            bottom: 1,
        };

        assert!(bgra_image_region(&rgba, 2, 2, &region).is_none());
    }

    #[tokio::test]
    async fn ssh_tunnel_route_does_not_sample_loopback_tcp_rtt() {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind listener");
        let stream = TcpStream::connect(listener.local_addr().expect("listener address"))
            .await
            .expect("connect loopback socket");

        assert!(tcp_rtt_sampler_for_route(&stream, true).is_none());
        #[cfg(target_os = "macos")]
        assert!(tcp_rtt_sampler_for_route(&stream, false).is_some());
    }
}

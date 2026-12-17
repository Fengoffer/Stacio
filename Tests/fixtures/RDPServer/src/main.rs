//! A loopback-only RDP server for the saved desktop/SSH-forward acceptance test.
use std::{
    io::Write,
    num::{NonZeroU16, NonZeroUsize},
    path::PathBuf,
};

use async_trait::async_trait;
use ironrdp_cliprdr::{
    backend::{ClipboardMessage, CliprdrBackend, CliprdrBackendFactory},
    pdu::{
        ClipboardFormat, ClipboardFormatId, ClipboardFormatName, ClipboardGeneralCapabilityFlags,
        FileContentsFlags, FileContentsRequest, FileContentsResponse, FileDescriptor,
        FormatDataRequest, FormatDataResponse, LockDataId,
    },
};
use ironrdp_core::impl_as_any;
use ironrdp_displaycontrol::pdu::DisplayControlMonitorLayout;
use ironrdp_server::{
    BitmapUpdate, CliprdrServerFactory, Credentials, DesktopSize, DisplayUpdate, KeyboardEvent,
    MouseEvent, PixelFormat, RGBAPointer, RdpServer, RdpServerDisplay, RdpServerDisplayUpdates,
    RdpServerInputHandler, ServerEvent, ServerEventSender, TlsIdentityCtx,
};
use tokio::sync::{mpsc::UnboundedSender, watch};

fn desktop_size() -> DesktopSize {
    if std::env::var("STACIO_RDP_EXTENDED").as_deref() == Ok("1") {
        DesktopSize {
            width: 3156,
            height: 2004,
        }
    } else {
        DesktopSize {
            width: 400,
            height: 300,
        }
    }
}

struct Display(watch::Sender<()>, PathBuf, watch::Sender<DesktopSize>);
struct Updates(u8, watch::Receiver<()>, watch::Receiver<DesktopSize>);

#[async_trait]
impl RdpServerDisplay for Display {
    async fn size(&mut self) -> DesktopSize {
        *self.2.borrow()
    }
    async fn updates(&mut self) -> anyhow::Result<Box<dyn RdpServerDisplayUpdates>> {
        Ok(Box::new(Updates(0, self.0.subscribe(), self.2.subscribe())))
    }

    fn request_layout(&mut self, layout: DisplayControlMonitorLayout) {
        // Exercise both an ignored layout and a full deactivation/reactivation.
        let (width, height) = layout.monitors()[0].dimensions();
        std::fs::write(self.1.join("rdp-layout"), format!("{width}x{height}")).unwrap();
        if std::fs::remove_file(self.1.join("rdp-accept-layout")).is_ok() {
            self.2.send_replace(DesktopSize {
                width: width.try_into().unwrap(),
                height: height.try_into().unwrap(),
            });
        }
    }
}

#[async_trait]
impl RdpServerDisplayUpdates for Updates {
    async fn next_update(&mut self) -> anyhow::Result<Option<DisplayUpdate>> {
        match self.0 {
            0 => self.0 = 1,
            1 => {
                // Supply a cursor shape, with no echo of client mouse positions.
                self.0 = 2;
                return Ok(Some(DisplayUpdate::RGBAPointer(RGBAPointer {
                    cache_index: 0,
                    width: 16,
                    height: 16,
                    hot_x: 2,
                    hot_y: 3,
                    data: [255, 255, 255, 255].repeat(16 * 16),
                })));
            }
            _ => {
                tokio::select! {
                    click = self.1.changed() => click?,
                    change = self.2.changed() => {
                        change?;
                        return Ok(Some(DisplayUpdate::Resize(*self.2.borrow_and_update())));
                    }
                }
                // Toggle the patch on every click so repeated full-screen cycles
                // must each receive a fresh acknowledgement on the same connection.
                self.0 ^= 1;
                let intensity = if self.0 == 3 { 255 } else { 64 };
                return Ok(Some(DisplayUpdate::Bitmap(BitmapUpdate {
                    x: 0,
                    y: 0,
                    width: NonZeroU16::new(16).unwrap(),
                    height: NonZeroU16::new(16).unwrap(),
                    format: PixelFormat::RgbA32,
                    data: [intensity, intensity, intensity, 255].repeat(16 * 16).into(),
                    stride: NonZeroUsize::new(16 * 4).unwrap(),
                })));
            }
        }
        let DesktopSize { width, height } = *self.2.borrow();
        Ok(Some(DisplayUpdate::Bitmap(BitmapUpdate {
            x: 0,
            y: 0,
            width: NonZeroU16::new(width).unwrap(),
            height: NonZeroU16::new(height).unwrap(),
            format: PixelFormat::RgbA32,
            data: [16, 32, 64, 255]
                .repeat(usize::from(width) * usize::from(height))
                .into(),
            stride: NonZeroUsize::new(usize::from(width) * 4).unwrap(),
        })))
    }
}

struct Input(PathBuf, watch::Sender<()>);

impl RdpServerInputHandler for Input {
    fn keyboard(&mut self, event: KeyboardEvent) {
        match event {
            KeyboardEvent::Pressed {
                code: 0x1d | 0x2f | 0x5b, ..
            }
            | KeyboardEvent::Released {
                code: 0x1d | 0x2f | 0x5b, ..
            } => {
                let mut keys = std::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(self.0.join("rdp-paste-keys"))
                    .unwrap();
                let byte = match event {
                    KeyboardEvent::Pressed { code, .. } => code,
                    KeyboardEvent::Released { code, .. } => code | 0x80,
                    _ => unreachable!(),
                };
                keys.write_all(&[byte]).unwrap();
            }
            _ => {}
        }
        if matches!(event, KeyboardEvent::Pressed { code: 0x1e, .. }) {
            std::fs::write(self.0.join("rdp-key"), b"ok").unwrap();
        }
    }
    fn mouse(&mut self, event: MouseEvent) {
        let mut log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.0.join("rdp-mouse"))
            .unwrap();
        writeln!(log, "{event:?}").unwrap();
        if matches!(event, MouseEvent::RightReleased) {
            self.1.send_replace(());
        }
    }
}

#[derive(Clone, Debug)]
struct ClipboardSink {
    root: PathBuf,
    sender: Option<UnboundedSender<ServerEvent>>,
}

impl_as_any!(ClipboardSink);

impl CliprdrServerFactory for ClipboardSink {}

impl ServerEventSender for ClipboardSink {
    fn set_sender(&mut self, sender: UnboundedSender<ServerEvent>) {
        self.sender = Some(sender);
    }
}

impl CliprdrBackendFactory for ClipboardSink {
    fn build_cliprdr_backend(&self) -> Box<dyn CliprdrBackend> {
        Box::new(self.clone())
    }
}

impl CliprdrBackend for ClipboardSink {
    fn temporary_directory(&self) -> &str {
        "C:\\Temp"
    }
    fn client_capabilities(&self) -> ClipboardGeneralCapabilityFlags {
        ClipboardGeneralCapabilityFlags::STREAM_FILECLIP_ENABLED
            | ClipboardGeneralCapabilityFlags::FILECLIP_NO_FILE_PATHS
            | ClipboardGeneralCapabilityFlags::HUGE_FILE_SUPPORT_ENABLED
    }
    fn on_ready(&mut self) {}
    fn on_request_format_list(&mut self) {}
    fn on_process_negotiated_capabilities(&mut self, _: ClipboardGeneralCapabilityFlags) {}
    fn on_remote_copy(&mut self, formats: &[ClipboardFormat]) {
        if let Some(list) = formats
            .iter()
            .find(|f| f.name() == Some(&ClipboardFormatName::FILE_LIST))
        {
            if let Some(sender) = &self.sender {
                let _ = sender.send(ServerEvent::Clipboard(ClipboardMessage::SendInitiatePaste(
                    list.id(),
                )));
            }
            return;
        }
        let unicode = ClipboardFormatId::CF_UNICODETEXT;
        if formats.iter().any(|format| format.id() == unicode) {
            if let Some(sender) = &self.sender {
                let _ = sender.send(ServerEvent::Clipboard(ClipboardMessage::SendInitiatePaste(
                    unicode,
                )));
            }
        }
    }
    fn on_format_data_request(&mut self, _: FormatDataRequest) {}
    fn on_format_data_response(&mut self, response: FormatDataResponse<'_>) {
        let expected: Vec<_> = "Stacio 剪贴板"
            .encode_utf16()
            .chain([0])
            .flat_map(u16::to_le_bytes)
            .collect();
        if !response.is_error() && response.data() == expected {
            std::fs::write(self.root.join("rdp-clipboard"), b"ok").unwrap();
        }
    }
    fn on_file_contents_request(&mut self, _: FileContentsRequest) {}
    fn on_remote_file_list(&mut self, files: &[FileDescriptor], data_id: Option<u32>) {
        let Some(sender) = &self.sender else { return };
        for (index, file) in files.iter().enumerate() {
            let stream = match (file.relative_path.as_deref(), file.name.as_str()) {
                (None, "报告.txt") => 10,
                (None, "sample.bin") => 20,
                (Some("资料"), "记录.txt") => 30,
                _ => continue,
            };
            for (offset, flags, position, requested_size) in [
                (0, FileContentsFlags::SIZE, 0, 8),
                (1, FileContentsFlags::RANGE, 0, 5),
                (
                    2,
                    FileContentsFlags::RANGE,
                    5,
                    u32::try_from(file.file_size.unwrap() - 5).unwrap(),
                ),
            ] {
                let request = FileContentsRequest {
                    stream_id: stream + offset,
                    index: index as i32,
                    flags,
                    position,
                    requested_size,
                    data_id,
                };
                let _ = sender.send(ServerEvent::Clipboard(
                    ClipboardMessage::SendFileContentsRequest(request),
                ));
            }
        }
    }
    fn on_file_contents_response(&mut self, response: FileContentsResponse<'_>) {
        if !response.is_error() {
            std::fs::write(
                self.root.join(format!("rdp-data-{}", response.stream_id())),
                response.data(),
            )
            .unwrap();
        }
    }
    fn on_lock(&mut self, _: LockDataId) {}
    fn on_unlock(&mut self, _: LockDataId) {}
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> anyhow::Result<()> {
    let fixture = PathBuf::from(
        std::env::args_os()
            .nth(1)
            .ok_or_else(|| anyhow::anyhow!("missing fixture directory"))?,
    );
    let tls = TlsIdentityCtx::init_from_paths(
        &fixture.join("rdp-cert.pem"),
        &fixture.join("rdp-key.pem"),
    )?;
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0)).await?;
    let address = listener.local_addr()?;
    let (feedback, _) = watch::channel(());
    let (size, _) = watch::channel(desktop_size());
    let mut server = RdpServer::builder()
        .with_addr(address)
        .with_hybrid(tls.make_acceptor()?, tls.pub_key)
        .with_input_handler(Input(fixture.clone(), feedback.clone()))
        .with_display_handler(Display(feedback, fixture.clone(), size.clone()))
        .with_cliprdr_factory(Some(Box::new(ClipboardSink {
            root: fixture.clone(),
            sender: None,
        })))
        .build();
    server.set_credentials(Some(Credentials {
        username: "fixture".into(),
        password: "fixture".into(),
        domain: None,
    }));
    std::fs::write(fixture.join("rdp-port"), address.port().to_string())?;
    let mut accepted = std::fs::File::create(fixture.join("rdp-connections"))?;
    loop {
        let (stream, _) = listener.accept().await?;
        size.send_replace(desktop_size());
        accepted.write_all(b"+")?;
        let interrupt = async {
            loop {
                if std::fs::remove_file(fixture.join("rdp-drop")).is_ok() {
                    return;
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
        };
        tokio::select! {
            result = server.run_connection(stream) => {
                if let Err(error) = result { eprintln!("fixture session: {error:#}"); }
            }
            _ = interrupt => {}
        }
    }
}

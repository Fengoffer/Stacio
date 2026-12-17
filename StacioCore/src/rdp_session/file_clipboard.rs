//! Outbound RDPECLIP. Only files explicitly offered by a local user are addressable.
use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

use ironrdp_cliprdr::backend::ClipboardMessage;
use ironrdp_cliprdr::pdu::{
    ClipboardFileAttributes, ClipboardGeneralCapabilityFlags as Caps, FileContentsFlags,
    FileContentsRequest, FileContentsResponse, FileDescriptor,
};

use super::ClipboardMessageBridge;

const MAX_ENTRIES: usize = 128;
const FILE_IDLE_LIMIT: Duration = Duration::from_secs(300);
const MAX_CHUNK: u32 = 4 * 1024 * 1024;

#[derive(Debug, thiserror::Error, uniffi::Error, PartialEq)]
pub enum RdpFilePasteError {
    #[error("Clipboard file transfer was not negotiated")]
    Unsupported,
    #[error("File cannot be opened for reading")]
    Unreadable,
    #[error("Clipboard selection is too large")]
    TooManyItems,
    #[error("This file requires large file transfer support")]
    TooLarge,
    #[error("File name is not valid on Windows or conflicts with another file")]
    InvalidName,
    #[error("The remote clipboard did not accept these files")]
    Rejected,
    #[error("The clipboard contents changed")]
    Superseded,
}
use RdpFilePasteError as PasteError;

#[derive(Default)]
struct Selection {
    descriptors: Vec<FileDescriptor>,
    files: Vec<Option<Arc<File>>>,
    names: HashSet<String>,
}

impl Selection {
    fn open(paths: Vec<String>, huge: bool) -> Result<Self, PasteError> {
        if paths.is_empty() {
            return Err(PasteError::Unreadable);
        }
        let mut selected = Self::default();
        for path in paths {
            let path = Path::new(&path);
            if !path.is_absolute() {
                return Err(PasteError::Unreadable);
            }
            // Resolve the selected item's parent (e.g. /tmp -> /private/tmp),
            // then disallow links inside the supplied collection.
            let parent = path
                .parent()
                .ok_or(PasteError::Unreadable)?
                .canonicalize()
                .map_err(|_| PasteError::Unreadable)?;
            let name = path.file_name().ok_or(PasteError::Unreadable)?;
            selected.append(&parent.join(name), "", huge)?;
        }
        Ok(selected)
    }

    fn append(&mut self, path: &Path, parent: &str, huge: bool) -> Result<(), PasteError> {
        if self.files.len() >= MAX_ENTRIES {
            return Err(PasteError::TooManyItems);
        }
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(PasteError::InvalidName)?;
        let stem = name
            .split('.')
            .next()
            .unwrap_or_default()
            .trim_end()
            .to_ascii_uppercase();
        let device = matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
            || matches!(
                stem.as_bytes(),
                [b'C', b'O', b'M', b'1'..=b'9'] | [b'L', b'P', b'T', b'1'..=b'9']
            );
        let mut descriptor = FileDescriptor::new(name);
        let relative = if parent.is_empty() {
            name.to_owned()
        } else {
            descriptor = descriptor.with_relative_path(parent);
            format!("{parent}\\{name}")
        };
        if device
            || name.ends_with(['.', ' '])
            || name.chars().any(|c| c < ' ' || "<>:\"/\\|?*".contains(c))
            || name.encode_utf16().count() > 255
            || relative.encode_utf16().count() > 259
            || !self.names.insert(relative.to_lowercase())
        {
            return Err(PasteError::InvalidName);
        }
        let metadata = fs::symlink_metadata(path).map_err(|_| PasteError::Unreadable)?;
        if metadata.is_dir() {
            self.descriptors
                .push(descriptor.with_attributes(ClipboardFileAttributes::DIRECTORY));
            self.files.push(None);
            for child in fs::read_dir(path).map_err(|_| PasteError::Unreadable)? {
                let child = child.map_err(|_| PasteError::Unreadable)?;
                if child.file_name() != ".DS_Store" {
                    self.append(&child.path(), &relative, huge)?;
                }
            }
        } else if metadata.is_file() {
            #[cfg(target_os = "macos")]
            let no_follow = libc::O_NOFOLLOW_ANY;
            #[cfg(not(target_os = "macos"))]
            let no_follow = libc::O_NOFOLLOW;
            let file = OpenOptions::new()
                .read(true)
                .custom_flags(no_follow | libc::O_NONBLOCK)
                .open(path)
                .map_err(|_| PasteError::Unreadable)?;
            let opened = file.metadata().map_err(|_| PasteError::Unreadable)?;
            if !opened.is_file() || (opened.dev(), opened.ino()) != (metadata.dev(), metadata.ino())
            {
                return Err(PasteError::Unreadable);
            }
            if !huge && opened.len() > u64::from(u32::MAX) {
                return Err(PasteError::TooLarge);
            }
            self.descriptors.push(
                descriptor
                    .with_attributes(ClipboardFileAttributes::NORMAL)
                    .with_file_size(opened.len()),
            );
            self.files.push(Some(Arc::new(file)));
        } else {
            return Err(PasteError::Unreadable);
        }
        Ok(())
    }
}

// FormatListResponse carries no id. Count *all* advertisements, including the
// startup and text lists, so an earlier ACK can never trigger a file paste.
#[derive(Default)]
struct State {
    capabilities: Option<Caps>,
    ready: bool,
    sent: u64,
    acknowledged: u64,
    current: Option<Offer>,
    local_text: Option<String>,
    revision: u64,
}
struct Offer {
    id: u64,
    seq: u64,
    selection: Selection,
    reply: Option<mpsc::Sender<bool>>,
    pasted: bool,
    last_request: Instant,
}

#[derive(Default)]
pub(super) struct FileClipboard(Mutex<State>);

impl std::fmt::Debug for FileClipboard {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FileClipboard").finish_non_exhaustive()
    }
}

impl FileClipboard {
    pub(super) fn capabilities() -> Caps {
        Caps::STREAM_FILECLIP_ENABLED
            | Caps::FILECLIP_NO_FILE_PATHS
            | Caps::HUGE_FILE_SUPPORT_ENABLED
    }
    pub(super) fn negotiate(&self, caps: Caps) {
        self.0.lock().unwrap().capabilities = Some(caps);
    }
    pub(super) fn ready(&self) {
        self.0.lock().unwrap().ready = true;
    }
    pub(super) fn reset(&self) {
        *self.0.lock().unwrap() = State::default();
    }
    pub(super) fn remote_copy(&self) {
        let mut state = self.0.lock().unwrap();
        state.current = None;
        state.local_text = None;
        state.revision += 1;
    }

    pub(super) fn local_text(&self) -> Option<String> {
        self.0.lock().unwrap().local_text.clone()
    }

    pub(super) fn advertise_text(&self, bridge: &ClipboardMessageBridge, text: Option<String>) {
        let mut state = self.0.lock().unwrap();
        let initial = text.is_none();
        if let Some(text) = text {
            state.local_text = Some(text);
            state.current = None;
            state.revision += 1;
        }
        if initial || state.ready {
            let formats = if state.local_text.is_some() {
                super::unicode_text_formats()
            } else {
                vec![]
            };
            state.sent += 1;
            bridge.send(ClipboardMessage::SendInitiateCopy(formats));
        }
    }

    pub(super) fn acknowledge(&self, ok: bool) {
        let mut state = self.0.lock().unwrap();
        if state.acknowledged >= state.sent {
            return;
        }
        state.acknowledged += 1;
        let seq = state.acknowledged;
        if let Some(current) = state.current.as_mut().filter(|c| c.seq == seq) {
            if let Some(reply) = current.reply.take() {
                if reply.send(ok).is_err() || !ok {
                    state.current = None;
                }
            }
        }
    }

    pub(super) fn prepare(
        &self,
        bridge: &ClipboardMessageBridge,
        paths: Vec<String>,
    ) -> Result<u64, PasteError> {
        let (caps, previous) = {
            let state = self.0.lock().unwrap();
            let caps = state.capabilities.ok_or(PasteError::Unsupported)?;
            if !state.ready || !caps.contains(Caps::STREAM_FILECLIP_ENABLED) {
                return Err(PasteError::Unsupported);
            }
            (caps, state.revision)
        };
        let mut selection = Selection::open(paths, caps.contains(Caps::HUGE_FILE_SUPPORT_ENABLED))?;
        let (tx, rx) = mpsc::channel();
        static NEXT_ID: AtomicU64 = AtomicU64::new(1);
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        {
            let mut state = self.0.lock().unwrap();
            if !bridge.activity.is_active() || !state.ready || previous != state.revision {
                return Err(PasteError::Superseded);
            }
            state.sent += 1;
            state.revision += 1;
            state.local_text = None;
            let seq = state.sent;
            let descriptors = selection.descriptors.clone();
            selection.names.clear();
            state.current = Some(Offer {
                id,
                seq,
                selection,
                reply: Some(tx),
                pasted: false,
                last_request: Instant::now(),
            });
            bridge.send(ClipboardMessage::SendInitiateFileCopy(descriptors));
        }
        // No RDP input or lifecycle lock is held during disk I/O or the ACK wait.
        match rx.recv_timeout(Duration::from_secs(5)) {
            Ok(true) => {
                Self::expire_idle(&bridge.files, id);
                Ok(id)
            }
            Ok(false) => Err(PasteError::Rejected),
            Err(mpsc::RecvTimeoutError::Disconnected) => Err(PasteError::Superseded),
            Err(mpsc::RecvTimeoutError::Timeout) => {
                self.finish(id, false, || {});
                Err(PasteError::Rejected)
            }
        }
    }

    // Windows can request more chunks after a long copy. Release the open
    // files only after inactivity, without retaining the session itself.
    fn expire_idle(files: &Arc<Self>, id: u64) {
        let weak = Arc::downgrade(files);
        super::shared_runtime().spawn(async move {
            let mut delay = FILE_IDLE_LIMIT;
            loop {
                tokio::time::sleep(delay).await;
                let Some(active) = weak.upgrade() else { return };
                let mut state = active.0.lock().unwrap();
                let Some(offer) = state.current.as_ref().filter(|it| it.id == id) else {
                    return;
                };
                delay = FILE_IDLE_LIMIT.saturating_sub(offer.last_request.elapsed());
                if delay.is_zero() {
                    state.current = None;
                    return;
                }
            }
        });
    }

    pub(super) fn finish(&self, id: u64, paste: bool, dispatch: impl FnOnce()) -> bool {
        let mut state = self.0.lock().unwrap();
        let Some(offer) = state.current.as_mut().filter(|o| o.id == id && !o.pasted) else {
            return false;
        };
        if !paste || offer.reply.is_some() {
            state.current = None;
            return false;
        }
        offer.pasted = true;
        dispatch();
        true
    }

    fn requested_file(&self, req: &FileContentsRequest) -> Option<(u64, Arc<File>, u64)> {
        let mut state = self.0.lock().unwrap();
        let offer = state.current.as_mut()?;
        let idx = usize::try_from(req.index).ok()?;
        let file = offer.selection.files.get(idx)?.as_ref()?.clone();
        let size = offer.selection.descriptors.get(idx)?.file_size?;
        offer.last_request = Instant::now();
        Some((offer.seq, file, size))
    }

    pub(super) fn respond(bridge: &ClipboardMessageBridge, req: FileContentsRequest) {
        let fail = || {
            bridge.send(ClipboardMessage::SendFileContentsResponse(
                FileContentsResponse::new_error(req.stream_id),
            ))
        };
        let Some((seq, file, size)) = bridge.files.requested_file(&req) else {
            return fail();
        };
        if req.flags == FileContentsFlags::SIZE && req.position == 0 && req.requested_size == 8 {
            return bridge.send(ClipboardMessage::SendFileContentsResponse(
                FileContentsResponse::new_size_response(req.stream_id, size),
            ));
        }
        if req.flags != FileContentsFlags::RANGE
            || req.position > size
            || req.requested_size > MAX_CHUNK
        {
            return fail();
        }
        let Ok(permit) = bridge.read_slots.clone().try_acquire_owned() else {
            return fail();
        };
        let bridge = bridge.clone();
        super::shared_runtime().spawn_blocking(move || {
            let _permit = permit;
            let mut data =
                vec![0; (size - req.position).min(u64::from(req.requested_size)) as usize];
            let valid = file.read_exact_at(&mut data, req.position).is_ok()
                && bridge
                    .files
                    .0
                    .lock()
                    .unwrap()
                    .current
                    .as_ref()
                    .is_some_and(|offer| offer.seq == seq);
            let response = if valid {
                FileContentsResponse::new_data_response(req.stream_id, data)
            } else {
                FileContentsResponse::new_error(req.stream_id)
            };
            bridge.send(ClipboardMessage::SendFileContentsResponse(response));
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp_client::rdp::RdpInputEvent;
    use std::os::unix::fs::symlink;
    use tokio::sync::mpsc::UnboundedReceiver;

    fn connected() -> (ClipboardMessageBridge, UnboundedReceiver<RdpInputEvent>) {
        let bridge = ClipboardMessageBridge::default();
        let (sender, receiver) = tokio::sync::mpsc::unbounded_channel();
        bridge.set_input_sender(sender);
        bridge.files.negotiate(FileClipboard::capabilities());
        bridge.files.ready();
        (bridge, receiver)
    }

    fn offer(
        bridge: &ClipboardMessageBridge,
        receiver: &mut UnboundedReceiver<RdpInputEvent>,
    ) -> std::thread::JoinHandle<Result<u64, PasteError>> {
        let client = bridge.clone();
        let worker = std::thread::spawn(move || {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("文档.bin");
            fs::write(&path, b"hello").unwrap();
            client
                .files
                .prepare(&client, vec![path.to_string_lossy().into_owned()])
        });
        match receiver.blocking_recv().unwrap() {
            RdpInputEvent::Clipboard(ClipboardMessage::SendInitiateFileCopy(files)) => {
                assert_eq!(files.len(), 1);
                assert_eq!(files[0].name, "文档.bin");
                assert_eq!(files[0].relative_path, None);
            }
            _ => panic!("expected file list"),
        }
        worker
    }

    #[test]
    fn paste_waits_for_its_own_ack_and_can_only_commit_once() {
        let (bridge, mut receiver) = connected();
        bridge
            .files
            .advertise_text(&bridge, Some("previous".into()));
        receiver.try_recv().unwrap();
        let worker = offer(&bridge, &mut receiver);
        assert_eq!(bridge.files.local_text(), None);
        bridge.files.acknowledge(false); // reply to the text, not the file list
        bridge.files.acknowledge(true);
        let id = worker.join().unwrap().unwrap();
        assert!(bridge.files.finish(id, true, || {}));
        assert!(!bridge.files.finish(id, true, || unreachable!()));
        let (other, mut other_receiver) = connected();
        let next = offer(&other, &mut other_receiver);
        other.files.acknowledge(true);
        let new_id = next.join().unwrap().unwrap();
        assert!(!other.files.finish(id, true, || unreachable!()));
        assert!(!other.files.finish(new_id, false, || unreachable!()));
        assert!(other.files.0.lock().unwrap().current.is_none());
    }

    #[test]
    fn inactive_rejected_and_superseded_files_are_unavailable() {
        let (bridge, mut receiver) = connected();
        let worker = offer(&bridge, &mut receiver);
        bridge.files.acknowledge(false);
        assert_eq!(worker.join().unwrap(), Err(PasteError::Rejected));
        assert!(bridge.files.0.lock().unwrap().current.is_none());
        let worker = offer(&bridge, &mut receiver);
        bridge.files.remote_copy();
        bridge.files.acknowledge(true);
        assert_eq!(worker.join().unwrap(), Err(PasteError::Superseded));
        let worker = offer(&bridge, &mut receiver);
        bridge.files.reset();
        assert_eq!(worker.join().unwrap(), Err(PasteError::Superseded));
        assert_eq!(
            bridge.files.prepare(&bridge, vec![]),
            Err(PasteError::Unsupported)
        );
        bridge.files.negotiate(Caps::empty());
        bridge.files.ready();
        assert_eq!(
            bridge.files.prepare(&bridge, vec![]),
            Err(PasteError::Unsupported)
        );
    }

    #[test]
    fn serves_only_offered_files_with_bounded_reads() {
        let (bridge, mut receiver) = connected();
        let worker = offer(&bridge, &mut receiver);
        bridge.files.acknowledge(true);
        let id = worker.join().unwrap().unwrap();
        assert!(bridge.files.finish(id, true, || {}));
        let read = |index, position, requested_size, out: &mut UnboundedReceiver<RdpInputEvent>| {
            FileClipboard::respond(
                &bridge,
                FileContentsRequest {
                    stream_id: 7,
                    index,
                    flags: FileContentsFlags::RANGE,
                    position,
                    requested_size,
                    data_id: None,
                },
            );
            let Some(RdpInputEvent::Clipboard(ClipboardMessage::SendFileContentsResponse(r))) =
                out.blocking_recv()
            else {
                panic!("file data")
            };
            assert_eq!(r.stream_id(), 7);
            r
        };
        assert!(read(-1, 0, 1, &mut receiver).is_error());
        assert!(read(1, 0, 1, &mut receiver).is_error());
        assert!(read(0, u64::MAX, 1, &mut receiver).is_error());
        assert!(read(0, 0, MAX_CHUNK + 1, &mut receiver).is_error());
        assert_eq!(read(0, 2, 5, &mut receiver).data(), b"llo");
        bridge.files.remote_copy();
        assert!(read(0, 0, 1, &mut receiver).is_error());
    }

    #[test]
    fn rejects_ambiguous_names_and_does_not_follow_links_in_folders() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("folder");
        fs::create_dir(&root).unwrap();
        fs::write(dir.path().join("outside"), b"ignored").unwrap();
        symlink(dir.path().join("outside"), root.join("link")).unwrap();
        let path = root.to_string_lossy().into_owned();
        assert_eq!(
            Selection::open(vec![path.clone()], true).err(),
            Some(PasteError::Unreadable)
        );
        fs::remove_file(root.join("link")).unwrap();
        fs::write(root.join("CON.txt"), []).unwrap();
        assert_eq!(
            Selection::open(vec![path.clone()], true).err(),
            Some(PasteError::InvalidName)
        );
        fs::remove_file(root.join("CON.txt")).unwrap();
        fs::write(root.join("空.txt"), []).unwrap();
        let valid = Selection::open(vec![path.clone()], true).unwrap();
        assert_eq!(valid.descriptors[1].file_size, Some(0));
        assert_eq!(
            valid.descriptors[1].relative_path.as_deref(),
            Some("folder")
        );
        assert_eq!(
            Selection::open(vec![path.clone(), path], true).err(),
            Some(PasteError::InvalidName)
        );
    }
}

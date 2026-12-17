//! One explicit directory per desktop. All channel mutations run on the RDP
//! loop. Opening the directory and waiting for Windows happen on a caller worker.
use super::{RdpInputEvent, RdpRedirectError as Error, ValidatedDrive};
use ironrdp_client::rdp::DriveUpdate;
use ironrdp_core::impl_as_any;
use ironrdp_pdu::PduResult;
use ironrdp_rdpdr::pdu::efs::{
    DeviceControlRequest, NtStatus, ServerDeviceAnnounceResponse, ServerDriveIoRequest,
};
use ironrdp_rdpdr::pdu::esc::{ScardCall, ScardIoCtlCode};
use ironrdp_rdpdr::pdu::RdpdrPdu;
use ironrdp_rdpdr::{Rdpdr, RdpdrBackend};
use ironrdp_rdpdr_native::backend::NixRdpdrBackend;
use ironrdp_svc::SvcMessage;
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

const RESPONSE_TIMEOUT: Duration = Duration::from_secs(8);
use tokio::sync::mpsc::UnboundedSender;

type Reply = mpsc::Sender<Result<(), Error>>;

#[derive(Default)]
struct State {
    next: u32,
    desired: Option<ValidatedDrive>,
    accepted: bool,
    announced: Option<Instant>,
    failure: Option<Error>,
}

#[derive(Default, Clone)]
pub(super) struct Drives(Arc<Mutex<State>>);

struct Mount {
    id: u32,
    request: Arc<()>,
    root: Option<Box<NixRdpdrBackend>>,
    reply: Option<Reply>,
}

struct Backend {
    drives: Drives,
    logged_on: bool,
    mount: Option<Mount>,
}
impl_as_any!(Backend);

// No local path or directory handle in diagnostic messages.
impl std::fmt::Debug for Backend {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DesktopDrive")
            .field("logged_on", &self.logged_on)
            .finish_non_exhaustive()
    }
}

fn open(drive: &ValidatedDrive) -> Result<Box<NixRdpdrBackend>, Error> {
    let path = drive.local_path.to_str().ok_or(Error::LocalAccess)?;
    let root = NixRdpdrBackend::new(format!("{}/", path.trim_end_matches('/')));
    // Validation and channel registration can be separated by a handshake.
    // Do not transfer the user's selection to a replacement at the same path.
    if root.root_identity() != Some(drive.identity) {
        return Err(Error::LocalAccess);
    }
    Ok(Box::new(root))
}

impl Drives {
    pub(super) fn new(desired: Option<ValidatedDrive>) -> Self {
        Self(Arc::new(Mutex::new(State {
            desired,
            ..State::default()
        })))
    }

    pub(super) fn in_use(&self) -> bool {
        self.0.lock().unwrap().desired.is_some()
    }

    pub(super) fn current(&self) -> Result<Option<String>, Error> {
        let state = self.0.lock().unwrap();
        if let Some(error) = state.failure {
            return Err(error);
        }
        match &state.desired {
            Some(drive) if state.accepted => Ok(Some(format!(
                "{}:{}",
                drive.name,
                drive.local_path.display()
            ))),
            Some(_)
                if state
                    .announced
                    .is_some_and(|sent| sent.elapsed() >= RESPONSE_TIMEOUT) =>
            {
                Err(Error::Timeout)
            }
            Some(_) if state.announced.is_none() => Err(Error::DriveUnavailable),
            Some(_) => Err(Error::Pending),
            None => Ok(None),
        }
    }

    pub(super) fn channel(&self) -> Rdpdr {
        let desired = self.0.lock().unwrap().desired.clone();
        let mut initial = None;
        let mut mount = None;
        if let Some(drive) = desired {
            let root = open(&drive);
            let mut state = self.0.lock().unwrap();
            state.accepted = false;
            state.announced = None;
            match root {
                Ok(root) => {
                    state.next += 1;
                    state.failure = None;
                    initial = Some(vec![(state.next, drive.name)]);
                    mount = Some(Mount {
                        id: state.next,
                        request: Arc::new(()),
                        root: Some(root),
                        reply: None,
                    });
                }
                Err(error) => {
                    state.desired = None;
                    state.failure = Some(error);
                }
            }
        }
        Rdpdr::new(
            Box::new(Backend {
                drives: self.clone(),
                logged_on: false,
                mount,
            }),
            "Stacio".into(),
        )
        .with_drives(initial)
    }

    pub(super) fn change(
        &self,
        sender: &UnboundedSender<RdpInputEvent>,
        drive: Option<ValidatedDrive>,
    ) -> Result<(), Error> {
        let next = drive
            .map(|info| open(&info).map(|root| (info, root)))
            .transpose()?;
        let (tx, rx) = mpsc::channel();
        let request = Arc::new(());
        let deadline = Instant::now() + RESPONSE_TIMEOUT;
        let event = Change {
            drives: self.clone(),
            request: request.clone(),
            operation: Operation::Set(next, tx, deadline),
        };
        sender
            .send(RdpInputEvent::DriveUpdate(Box::new(event)))
            .map_err(|_| Error::Disconnected)?;
        match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            Ok(value) => value,
            Err(mpsc::RecvTimeoutError::Disconnected) => Err(Error::DriveUnavailable),
            Err(mpsc::RecvTimeoutError::Timeout) => {
                let cancel = Change {
                    drives: self.clone(),
                    request,
                    operation: Operation::Cancel,
                };
                let _ = sender.send(RdpInputEvent::DriveUpdate(Box::new(cancel)));
                Err(Error::Timeout)
            }
        }
    }
}

enum Operation {
    Set(
        Option<(ValidatedDrive, Box<NixRdpdrBackend>)>,
        Reply,
        Instant,
    ),
    Cancel,
}
struct Change {
    drives: Drives,
    request: Arc<()>,
    operation: Operation,
}
impl std::fmt::Debug for Change {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Update desktop drive")
    }
}

impl DriveUpdate for Change {
    fn apply(self: Box<Self>, channel: &mut Rdpdr) -> Vec<SvcMessage> {
        let Some(backend) = channel.downcast_backend_mut::<Backend>() else {
            return vec![];
        };
        if !Arc::ptr_eq(&self.drives.0, &backend.drives.0) {
            return vec![];
        }
        let mut state = self.drives.0.lock().unwrap();
        let next = match self.operation {
            Operation::Set(next, reply, deadline) => {
                if Instant::now() >= deadline {
                    let _ = reply.send(Err(Error::Timeout));
                    return vec![];
                }
                if !backend.logged_on && next.is_some() {
                    let _ = reply.send(Err(Error::DriveUnavailable));
                    return vec![];
                }
                Some((next, reply))
            }
            Operation::Cancel => {
                if !backend
                    .mount
                    .as_ref()
                    .is_some_and(|m| Arc::ptr_eq(&self.request, &m.request))
                {
                    return vec![];
                }
                None
            }
        };
        // Remove the old device from IronRDP before installing the next root.
        // A late I/O request for an old device id will then be ignored.
        let old = backend.mount.take().map(|mount| mount.id);
        let mut messages = vec![];
        if let Some(remove) = old.and_then(|id| channel.remove_device(id)) {
            messages.push(SvcMessage::from(RdpdrPdu::ClientDeviceListRemove(remove)));
        }
        state.accepted = false;
        state.announced = None;
        state.desired = None;
        state.failure = None;
        match next {
            Some((Some((info, root)), reply)) => {
                state.next += 1;
                let id = state.next;
                let add = channel.add_drive(id, info.name.clone());
                state.desired = Some(info);
                state.announced = Some(Instant::now());
                channel.downcast_backend_mut::<Backend>().unwrap().mount = Some(Mount {
                    id,
                    root: Some(root),
                    request: self.request,
                    reply: Some(reply),
                });
                messages.push(SvcMessage::from(RdpdrPdu::ClientDeviceListAnnounce(add)));
            }
            Some((None, reply)) => {
                let _ = reply.send(Ok(()));
            }
            None => {
                state.failure = Some(Error::Timeout);
            }
        }
        messages
    }
}

impl RdpdrBackend for Backend {
    fn handle_user_logged_on(&mut self, _: &mut Rdpdr) -> PduResult<Vec<SvcMessage>> {
        self.logged_on = true;
        if let Some(mount) = &self.mount {
            let mut state = self.drives.0.lock().unwrap();
            if state.next == mount.id && state.announced.is_none() {
                state.announced = Some(Instant::now());
            }
        }
        Ok(Vec::new())
    }
    fn handle_server_device_announce_response(
        &mut self,
        pdu: ServerDeviceAnnounceResponse,
    ) -> PduResult<()> {
        let Some(mount) = self.mount.as_mut().filter(|m| m.id == pdu.device_id) else {
            return Ok(());
        };
        let mut state = self.drives.0.lock().unwrap();
        if state.next != pdu.device_id || state.accepted || state.desired.is_none() {
            return Ok(());
        }
        self.logged_on = true;
        let result = if state
            .announced
            .is_some_and(|sent| sent.elapsed() >= RESPONSE_TIMEOUT)
        {
            Err(Error::Timeout)
        } else if pdu.result_code != NtStatus::SUCCESS {
            Err(Error::DriveRejected)
        } else {
            Ok(())
        };
        // A caller that has already timed out cannot grant late access.
        let delivered = mount
            .reply
            .take()
            .is_none_or(|reply| reply.send(result).is_ok());
        if result.is_ok() && delivered {
            state.accepted = true;
        } else {
            state.desired = None;
            state.failure = Some(result.err().unwrap_or(Error::Timeout));
            // Keep the device ID so the next update also removes the rejected
            // entry from the channel's device list. Drop all local handles now.
            mount.root = None;
        }
        Ok(())
    }
    fn handle_drive_io_request(&mut self, req: ServerDriveIoRequest) -> PduResult<Vec<SvcMessage>> {
        let Some(mount) = self.mount.as_mut() else {
            return Ok(vec![]);
        };
        {
            let state = self.drives.0.lock().unwrap();
            if state.next != mount.id || !state.accepted {
                return Ok(vec![]);
            }
        }
        let Some(root) = mount.root.as_mut() else {
            return Ok(vec![]);
        };
        root.handle_drive_io_request(req)
    }
    fn handle_scard_call(
        &mut self,
        _: DeviceControlRequest<ScardIoCtlCode>,
        _: ScardCall,
    ) -> PduResult<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp_svc::SvcProcessor;

    fn validated(path: &std::path::Path) -> ValidatedDrive {
        super::super::validate_drive(Some("Shared".into()), Some(path.to_str().unwrap().into()))
            .unwrap()
            .unwrap()
    }

    #[test]
    fn replaced_root_must_be_selected_again_before_channel_announcement() {
        let root = tempfile::tempdir().unwrap();
        let selected = root.path().join("documents");
        std::fs::create_dir(&selected).unwrap();
        let drives = Drives::new(Some(validated(&selected)));
        std::fs::rename(&selected, root.path().join("moved")).unwrap();
        std::fs::create_dir(&selected).unwrap();
        let mut channel = drives.channel();
        channel.process(b"rDLU").unwrap();
        assert_eq!(drives.current(), Err(Error::LocalAccess));
        assert!(!drives.in_use());
        assert!(open(&validated(&selected)).is_ok());
    }

    #[test]
    fn late_or_superseded_device_reply_does_not_expose_a_directory() {
        let dir = tempfile::tempdir().unwrap();
        let info = validated(dir.path());
        let drives = Drives::new(Some(info.clone()));
        let mut channel = drives.channel();
        channel.process(b"rDLU").unwrap();
        drives.0.lock().unwrap().announced = Some(Instant::now() - RESPONSE_TIMEOUT);
        let reply = |id: u8| [b'r', b'D', b'r', b'd', id, 0, 0, 0, 0, 0, 0, 0];
        channel.process(&reply(1)).unwrap();
        assert_eq!(drives.current(), Err(Error::Timeout));
        assert!(!drives.in_use());
        let (send, receive) = mpsc::channel();
        let update = Change {
            drives: drives.clone(),
            request: Arc::new(()),
            operation: Operation::Set(
                Some((info.clone(), open(&info).unwrap())),
                send,
                Instant::now() + RESPONSE_TIMEOUT,
            ),
        };
        Box::new(update).apply(&mut channel);
        channel.process(&reply(1)).unwrap();
        assert_eq!(drives.current(), Err(Error::Pending));
        drop(receive);
        channel.process(&reply(2)).unwrap();
        assert_eq!(drives.current(), Err(Error::Timeout));
    }

    #[test]
    fn automatic_profile_changes_dont_interrupt_sharing() {
        let session = super::super::RdpSession::new();
        let (send, mut events) = tokio::sync::mpsc::unbounded_channel();
        *session.input.lock().unwrap() = Some(send);
        let dir = tempfile::tempdir().unwrap();
        *session.drives.lock().unwrap() = Some(Drives::new(Some(validated(dir.path()))));
        session.set_quality(1);
        assert!(events.try_recv().is_err());
        session.drives.lock().unwrap().take();
        session.set_quality(1);
        assert!(matches!(
            events.try_recv(),
            Ok(RdpInputEvent::GraphicsProfile { .. })
        ));
    }
}

//! Adapt the USB backend's current DVC traits to this client's existing DVC stack.
//! Only the encoded URBDRC payload crosses the version boundary; the old stack
//! still owns channel IDs, framing, fragmentation, and connection lifecycle.

use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};

use ironrdp_core::{Encode, EncodeResult, WriteCursor, impl_as_any};
use ironrdp_dvc::{DrdynvcClient, DvcChannelListener, DvcEncode, DvcMessage, DvcProcessor};
use ironrdp_pdu::{PduResult, pdu_other_err};
use ironrdp_rdpeusb::client::{UrbdrcControlClient, UrbdrcDeviceClient, UrbdrcListener};
use ironrdp_rdpeusb::io::CompletionData;
use ironrdp_rdpeusb_native::{Announcement, UrbdrcEvent, UrbdrcEventKind, UsbChannels};
use ironrdp_session::{ActiveStage, SessionResult};
use ironrdp_svc::{ChannelFlags, SvcMessage};
use tokio::sync::watch;

#[derive(Clone)]
pub(crate) struct ChannelActivity {
    active_devices: Arc<AtomicUsize>,
    updates: watch::Sender<usize>,
}

impl ChannelActivity {
    pub(crate) fn new(updates: watch::Sender<usize>) -> Self {
        Self {
            active_devices: Arc::new(AtomicUsize::new(0)),
            updates,
        }
    }

    fn opened(&self) {
        let active = self.active_devices.fetch_add(1, Ordering::AcqRel) + 1;
        self.updates.send_replace(active);
    }

    fn closed(&self) {
        if let Ok(previous) =
            self.active_devices
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |active| {
                    active.checked_sub(1)
                })
        {
            self.updates.send_replace(previous - 1);
        }
    }
}

pub(crate) struct Listener {
    inner: UrbdrcListener,
    activity: ChannelActivity,
    live: Option<UsbChannels>,
}

impl Listener {
    pub(crate) fn new(
        inner: UrbdrcListener,
        updates: watch::Sender<usize>,
        live: Option<UsbChannels>,
    ) -> Self {
        Self {
            inner,
            live,
            activity: ChannelActivity::new(updates),
        }
    }
}

impl DvcChannelListener for Listener {
    fn channel_name(&self) -> &str {
        ironrdp_dvc_usb::DvcChannelListener::channel_name(&self.inner)
    }

    fn create(&mut self, channel_id: u32) -> Option<Box<dyn DvcProcessor>> {
        let processor = ironrdp_dvc_usb::DvcChannelListener::create(&mut self.inner, channel_id)?;
        let is_device_channel = processor.as_any().is::<UrbdrcDeviceClient>();
        let activity = is_device_channel.then(|| {
            self.activity.opened();
            self.activity.clone()
        });
        Some(Box::new(Processor {
            live: self.live.clone(),
            channel_id,
            registered: false,
            inner: Mutex::new(processor),
            activity,
        }))
    }
}

// Legacy DynamicVirtualChannel exposes only a shared downcast. All processing
// still takes place on the RDP session loop, including backend completion events.
struct Processor {
    inner: Mutex<Box<dyn ironrdp_dvc_usb::DvcClientProcessor>>,
    activity: Option<ChannelActivity>,
    live: Option<UsbChannels>,
    channel_id: u32,
    registered: bool,
}

impl Processor {
    fn finish_device_channel(&mut self) {
        if let Some(live) = self.live.take() {
            live.closed(self.channel_id, self.activity.is_none());
        }
        if let Some(activity) = self.activity.take() {
            activity.closed();
        }
    }
}

impl Drop for Processor {
    fn drop(&mut self) {
        self.finish_device_channel();
    }
}

impl_as_any!(Processor);

impl DvcProcessor for Processor {
    fn channel_name(&self) -> &str {
        // Only this channel is wrapped by Listener.
        ironrdp_rdpeusb::CHANNEL_NAME
    }

    fn start(&mut self, id: u32) -> PduResult<Vec<DvcMessage>> {
        adapt(self.inner.get_mut().expect("USB processor lock").start(id))
    }

    fn process(&mut self, id: u32, payload: &[u8]) -> PduResult<Vec<DvcMessage>> {
        let inner = self.inner.get_mut().expect("USB processor lock");
        let result = adapt(inner.process(id, payload))?;
        if !self.registered
            && let Some(live) = &self.live
            && let Some(device) = inner.as_any().downcast_ref::<UrbdrcDeviceClient>()
            && device.ready_for_io()
        {
            // A DVC open alone doesn't mean Windows accepted ADD_DEVICE. Match
            // the first real request to this device's assigned interface.
            use ironrdp_core_usb::{Decode as _, ReadCursor};
            use ironrdp_rdpeusb::pdu::UrbdrcServerDevicePdu as Usb;
            let interface = match Usb::decode(&mut ReadCursor::new(payload)) {
                Ok(Usb::RegReqCb(p)) if p.request_completion.is_some() => Some(p.udev_iface),
                Ok(Usb::DevText(p)) => Some(p.udev_iface),
                Ok(Usb::IoCtl(p)) => Some(p.udev_iface),
                Ok(Usb::InternalIoCtl(p)) => Some(p.udev_iface),
                Ok(Usb::TransferIn(p)) => Some(p.udev_iface),
                Ok(Usb::TransferOut(p)) => Some(p.udev_iface),
                _ => None,
            };
            if interface == Some(device.udev_iface()) {
                live.registered(id);
                self.registered = true;
            }
        }
        Ok(result)
    }

    fn close(&mut self, id: u32) {
        self.inner.get_mut().expect("USB processor lock").close(id);
        self.finish_device_channel();
    }
}

struct Bytes(Vec<u8>);
impl DvcEncode for Bytes {}

impl Encode for Bytes {
    fn encode(&self, dst: &mut WriteCursor<'_>) -> EncodeResult<()> {
        self.0.encode(dst)
    }

    fn name(&self) -> &'static str {
        "URBDRC payload"
    }

    fn size(&self) -> usize {
        self.0.len()
    }
}

fn adapt_message(message: ironrdp_dvc_usb::DvcMessage) -> PduResult<DvcMessage> {
    let bytes = ironrdp_core_usb::encode_vec(message.as_ref())
        .map_err(|_| pdu_other_err!("could not encode URBDRC payload"))?;
    Ok(Box::new(Bytes(bytes)))
}

fn adapt<E>(messages: Result<Vec<ironrdp_dvc_usb::DvcMessage>, E>) -> PduResult<Vec<DvcMessage>> {
    messages
        .map_err(|_| pdu_other_err!("invalid URBDRC operation"))?
        .into_iter()
        .map(adapt_message)
        .collect()
}

pub(crate) fn process(
    stage: &mut ActiveStage,
    event: UrbdrcEvent,
) -> SessionResult<Option<(Vec<u8>, Option<Announcement>)>> {
    let Some(event) = event.into_current() else {
        return Ok(None);
    };
    let (messages, announcement): (Vec<SvcMessage>, _) = match event {
        UrbdrcEventKind::Completion {
            channel_id,
            request_id,
            completion,
        } => {
            let Some(wrapped) = stage
                .get_dvc_by_channel_id(channel_id)
                .and_then(|channel| channel.channel_processor_downcast_ref::<Processor>())
            else {
                return Ok(None);
            };
            let mut processor = wrapped.inner.lock().expect("USB processor lock");
            let Some(device) = processor.as_any_mut().downcast_mut::<UrbdrcDeviceClient>() else {
                return Ok(None);
            };
            let message = match completion {
                CompletionData::IoControl(value) => device.io_ctl_completion(request_id, value),
                CompletionData::InternalIoControl(value) => {
                    device.internal_io_ctl_completion(request_id, value)
                }
                CompletionData::TransferIn(value) => {
                    device.transfer_in_completion(request_id, value)
                }
                CompletionData::TransferOut(value) => {
                    device.transfer_out_completion(request_id, value)
                }
            };
            let Ok(message) = message else {
                return Ok(None);
            };
            (encode(channel_id, message)?, None)
        }
        UrbdrcEventKind::AddVirtualChannel {
            control_channel_id,
            announcement,
        } => {
            if announcement.is_unplugged() {
                return Ok(None);
            }
            let Some(wrapped) = stage
                .get_dvc_by_channel_id(control_channel_id)
                .and_then(|channel| channel.channel_processor_downcast_ref::<Processor>())
            else {
                return Ok(None);
            };
            let processor = wrapped.inner.lock().expect("USB processor lock");
            let Some(control) = processor.as_any().downcast_ref::<UrbdrcControlClient>() else {
                return Ok(None);
            };
            let Ok(message) = control.add_virtual_channel() else {
                return Ok(None);
            };
            (encode(control_channel_id, message)?, Some(announcement))
        }
        UrbdrcEventKind::CloseChannel { channel_id } => {
            let Some(drdynvc) = stage.get_svc_processor_mut::<DrdynvcClient>() else {
                return Ok(None);
            };
            if drdynvc
                .get_dvc_by_channel_id(channel_id)
                .and_then(|channel| channel.channel_processor_downcast_ref::<Processor>())
                .is_none()
            {
                return Ok(None);
            }
            let Some(message) = drdynvc.close_channel(channel_id) else {
                return Ok(None);
            };
            (vec![message], None)
        }
    };
    Ok(Some((stage.encode_dvc_messages(messages)?, announcement)))
}

fn encode(id: u32, message: ironrdp_dvc_usb::DvcMessage) -> SessionResult<Vec<SvcMessage>> {
    let message =
        adapt_message(message).map_err(|e| ironrdp_session::custom_err!("USB payload", e))?;
    ironrdp_dvc::encode_dvc_messages(id, vec![message], ChannelFlags::empty())
        .map_err(|e| ironrdp_session::custom_err!("USB channel", e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn channel_activity_tracks_each_redirected_device_and_never_underflows() {
        let (updates_sender, _) = watch::channel(0);
        let mut updates = updates_sender.subscribe();
        let activity = ChannelActivity::new(updates_sender);

        activity.opened();
        assert_eq!(*updates.borrow_and_update(), 1);

        activity.opened();
        activity.closed();
        assert_eq!(*updates.borrow_and_update(), 1);

        activity.closed();
        activity.closed();
        assert_eq!(*updates.borrow_and_update(), 0);
    }
}

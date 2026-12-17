//! Per-connection USB selection. No wildcard rules and no implicit device capture.
//! Calls that may block on the OS run on a worker, never on the RDP event loop.
use super::*;
use crate::UsbDeviceMatch;
use ironrdp_rdpeusb::client::UrbdrcListener;
use std::sync::Condvar;
use std::time::Instant;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UsbChangeError {
    Unavailable,
    Missing,
    Busy,
    Closed,
    Pending,
    Timeout,
}

#[derive(Clone, Default)]
pub struct LiveUsb(Arc<Control>);

#[derive(Default)]
struct Control {
    binding: Mutex<Binding>,
    changed: Condvar,
    worker: Mutex<()>,
}
#[derive(Default)]
struct Binding {
    manager: Weak<Shared>,
    initial_pending: bool,
    ready: bool,
    requested: Vec<String>,
    routes: HashMap<DeviceKey, String>,
    confirmed: std::collections::HashSet<u32>,
    error: Option<UsbChangeError>,
}

/// Events belong to one negotiated transport. A later connection can reuse the
/// same integer channel IDs while the last transport is still being dropped.
#[derive(Clone)]
pub struct UsbChannels {
    control: Arc<Control>,
    manager: Weak<Shared>,
}

impl LiveUsb {
    pub fn new(config: UsbRedirectionConfig) -> Self {
        let live = Self::default();
        live.0.binding.lock().unwrap().requested = instance_ids(config);
        live
    }

    pub fn listener(&self, sink: UrbdrcEventSink) -> (UrbdrcListener, UsbChannels) {
        // Empty policy keeps discovery from claiming unrelated or newly attached
        // hardware. On unplug the original manager still tears down the DVC.
        let manager = NusbDeviceManager::new(UsbRedirectionConfig::default(), sink);
        let weak = Arc::downgrade(&manager.shared);
        {
            let mut binding = self.0.binding.lock().unwrap();
            *binding = Binding {
                manager: weak.clone(),
                requested: std::mem::take(&mut binding.requested),
                ..Binding::default()
            };
            self.0.changed.notify_all();
        }
        let channels = UsbChannels {
            control: self.0.clone(),
            manager: weak.clone(),
        };
        let live = self.clone();
        let callback = move || {
            let mut binding = live.0.binding.lock().unwrap();
            if !binding.manager.ptr_eq(&weak) {
                return Ok(Vec::new());
            }
            binding.ready = true;
            if !binding.requested.is_empty() {
                let live = live.clone();
                binding.initial_pending = true;
                let wanted = binding.requested.clone();
                if thread::Builder::new()
                    .name("rdp-usb-initial".into())
                    .spawn(move || {
                        let _ =
                            live.apply(wanted, &weak, true, open_selected, Duration::from_secs(10));
                    })
                    .is_err()
                {
                    binding.initial_pending = false;
                    binding.error = Some(UsbChangeError::Busy);
                }
            }
            Ok(Vec::new())
        };
        (
            UrbdrcListener::new(Box::new(callback), Box::new(manager)),
            channels,
        )
    }

    pub fn change(&self, config: UsbRedirectionConfig) -> Result<(), UsbChangeError> {
        let manager = self.0.binding.lock().unwrap().manager.clone();
        self.apply(
            instance_ids(config),
            &manager,
            false,
            open_selected,
            Duration::from_secs(10),
        )
    }

    pub fn in_use(&self) -> bool {
        self.0.worker.try_lock().is_err() || !self.0.binding.lock().unwrap().requested.is_empty()
    }

    pub fn current(&self) -> Result<Vec<String>, UsbChangeError> {
        let binding = self.0.binding.lock().unwrap();
        let shared = binding.manager.upgrade().ok_or(UsbChangeError::Closed)?;
        if !binding.ready {
            return Err(UsbChangeError::Unavailable);
        }
        // Report the surviving subset, even after a partial change or unplug.
        if self.0.worker.try_lock().is_err() {
            return Err(UsbChangeError::Pending);
        }
        let state = shared.state();
        let mut ids: Vec<_> = binding
            .routes
            .iter()
            .filter_map(|(key, id)| {
                let channel = state.redirected.get(key)?.as_ref()?;
                binding
                    .confirmed
                    .contains(&channel.channel_id())
                    .then(|| id.clone())
            })
            .collect();
        if ids.is_empty() {
            if let Some(error) = binding.error {
                return Err(error);
            }
            if binding.initial_pending {
                return Err(UsbChangeError::Pending);
            }
            if !binding.requested.is_empty() {
                binding.check_state(&state, &binding.requested)?;
            }
        }
        ids.sort();
        Ok(ids)
    }
}

impl UsbChannels {
    /// Called by the DVC adapter after the server has registered the device.
    pub fn registered(&self, channel_id: u32) {
        let mut binding = self.control.binding.lock().unwrap();
        if !binding.manager.ptr_eq(&self.manager) {
            return;
        }
        binding.confirmed.insert(channel_id);
        self.control.changed.notify_all();
    }

    pub fn closed(&self, channel_id: u32, control: bool) {
        let mut binding = self.control.binding.lock().unwrap();
        if !binding.manager.ptr_eq(&self.manager) {
            return;
        }
        binding.confirmed.remove(&channel_id);
        if control {
            binding.ready = false;
            if let Some(shared) = binding.manager.upgrade() {
                for key in binding.routes.keys() {
                    unplugged(&shared, key);
                }
            }
            binding.routes.clear();
        }
        self.control.changed.notify_all();
    }
}
impl LiveUsb {
    fn apply(
        &self,
        wanted: Vec<String>,
        manager: &Weak<Shared>,
        initial: bool,
        open: impl FnOnce(&Arc<Shared>, &[String], &[String]) -> Result<Opened, UsbChangeError>,
        timeout: Duration,
    ) -> Result<(), UsbChangeError> {
        use UsbChangeError::*;
        let _exclusive = self.0.worker.lock().unwrap();
        let shared = manager.upgrade().ok_or(Unavailable)?;
        let mut binding = self.0.binding.lock().unwrap();
        if !binding.manager.ptr_eq(manager) {
            return Err(Closed);
        }
        if initial && !binding.initial_pending {
            return Ok(());
        }
        binding.initial_pending = false;
        if !binding.ready {
            if wanted.is_empty() {
                binding.requested.clear();
                binding.error = None;
                return Ok(());
            }
            return Err(Unavailable);
        }
        binding.error = None;
        binding.routes.retain(|key, id| {
            if !wanted.contains(id) {
                unplugged(&shared, key);
                return false;
            }
            is_redirected(&shared, key)
        });
        let retained: Vec<_> = binding.routes.values().cloned().collect();
        binding.requested = retained.clone();
        if retained.len() == wanted.len() {
            return Ok(());
        }
        drop(binding);
        let opened = open(&shared, &wanted, &retained);
        let mut binding = self.0.binding.lock().unwrap();
        if !binding.manager.ptr_eq(manager) || !binding.ready {
            return Err(Closed);
        }
        let opened = match opened {
            Ok(devices) => devices,
            Err(error) => {
                binding.error = Some(error);
                return Err(error);
            }
        };
        binding.requested = wanted.clone();
        let mut failed = None;
        for (id, device) in opened {
            let key = device.key();
            if !announce(&shared, device) {
                failed = Some(Closed);
                break;
            }
            binding.routes.insert(key, id);
        }
        let deadline = Instant::now() + timeout;
        let error = loop {
            if !binding.manager.ptr_eq(manager) || !binding.ready {
                return Err(Closed);
            }
            if let Some(error) = failed {
                break error;
            }
            match binding.check_state(&shared.state(), &wanted) {
                Ok(()) => return Ok(()),
                Err(Pending) => (),
                Err(error) => break error,
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break Timeout;
            }
            binding = self
                .0
                .changed
                .wait_timeout(binding, left.min(Duration::from_millis(200)))
                .unwrap()
                .0;
        };
        // Release only this update's additions. Do not reclaim an unchecked
        // device on an automatic re-dial, even if another addition failed.
        binding.routes.retain(|key, id| {
            if retained.contains(id) {
                return true;
            }
            unplugged(&shared, key);
            false
        });
        binding.requested = retained;
        binding.error = Some(error);
        Err(error)
    }
}
impl Binding {
    fn check_state(&self, state: &State, wanted: &[String]) -> Result<(), UsbChangeError> {
        for id in wanted {
            let (key, _) = self
                .routes
                .iter()
                .find(|(_, s)| *s == id)
                .ok_or(UsbChangeError::Closed)?;
            match state.redirected.get(key) {
                Some(Some(channel)) if self.confirmed.contains(&channel.channel_id()) => (),
                Some(_) => return Err(UsbChangeError::Pending),
                None => return Err(UsbChangeError::Closed),
            }
        }
        Ok(())
    }
}
fn instance_ids(config: UsbRedirectionConfig) -> Vec<String> {
    config
        .devices
        .into_iter()
        .filter_map(|rule| match rule {
            UsbDeviceMatch::InstanceId(id) => Some(id.to_ascii_uppercase()),
            _ => None,
        })
        .collect()
}

type Opened = Vec<(String, Box<dyn RedirectableDevice>)>;
fn open_selected(
    shared: &Arc<Shared>,
    wanted: &[String],
    retained: &[String],
) -> Result<Opened, UsbChangeError> {
    use UsbChangeError::*;
    // Subscribe first, to observe removal even while opening a device.
    if shared.state().discovery.is_none() {
        let discovery = start_nusb_discovery(shared);
        shared.state().discovery = discovery;
    }
    let devices = nusb::list_devices()
        .wait()
        .map_err(|_| Missing)?
        .map(|info| {
            let id = device::identity(&info);
            (info, id)
        })
        .collect::<Vec<_>>();
    let mut opened: Opened = vec![];
    for id in wanted {
        if retained.contains(id) {
            continue;
        }
        let mut matches = devices.iter().filter(|(_, i)| {
            i.instance_id
                .as_ref()
                .is_some_and(|v| v.eq_ignore_ascii_case(id))
        });
        let (info, identity) = matches.next().ok_or(Missing)?;
        if matches.next().is_some()
            || identity.device_class == 9
            || identity.interface_classes.contains(&9)
        {
            return Err(Missing);
        }
        let device = OpenedDevice::open(info, identity).map_err(|_| Busy)?;
        opened.push((id.clone(), Box::new(device)));
    }
    Ok(opened)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp_dvc::DvcChannelListener;
    use std::sync::mpsc;

    struct TestDevice;
    impl RedirectableDevice for TestDevice {
        fn key(&self) -> DeviceKey {
            DeviceKey::Fixture
        }
        fn vendor_product(&self) -> (u16, u16) {
            (1, 1)
        }
        fn start(
            self: Box<Self>,
            _: Reply,
            _: Arc<()>,
            _: Box<dyn FnOnce() + Send>,
        ) -> Box<dyn UrbdrcDeviceBackend> {
            unreachable!("the test supplies a simulated server channel")
        }
    }

    fn ready(live: &LiveUsb, sink: UrbdrcEventSink) -> (UrbdrcListener, UsbChannels) {
        let (mut listener, channels) = live.listener(sink);
        let mut control = listener.create(1).unwrap();
        let release = [0x4000_0002u32, 0, 1]
            .into_iter()
            .flat_map(u32::to_le_bytes)
            .collect::<Vec<_>>();
        control.process(1, &release).unwrap();
        (listener, channels)
    }

    #[test]
    fn live_usb_requires_confirmation_and_releases_deselected_devices() {
        let live = LiveUsb::default();
        let (tx, rx) = mpsc::channel();
        let sink: UrbdrcEventSink = Arc::new(move |event| tx.send(event).unwrap());
        let (_old, stale) = ready(&live, sink.clone());
        let (_listener, channels) = ready(&live, sink.clone());
        let manager = channels.manager.clone();
        let shared = manager.upgrade().unwrap();
        let token = Arc::new(());
        thread::scope(|scope| {
            let apply = scope.spawn(|| {
                live.apply(
                    vec!["ONE".into()],
                    &manager,
                    false,
                    |_, _, _| Ok(vec![("ONE".into(), Box::new(TestDevice))]),
                    Duration::from_secs(3),
                )
            });
            let event = rx
                .recv_timeout(Duration::from_secs(2))
                .unwrap()
                .into_current()
                .unwrap();
            let UrbdrcEventKind::AddVirtualChannel {
                control_channel_id: 1,
                announcement,
            } = event
            else {
                panic!()
            };
            announcement.sent();
            {
                let mut state = shared.state();
                let _device = state.pending.pop().unwrap().unwrap();
                state.redirected.insert(
                    DeviceKey::Fixture,
                    Some(Reply::new(2, &token, sink.clone())),
                );
            }
            stale.registered(2);
            stale.closed(1, true);
            channels.registered(3);
            assert_eq!(live.current(), Err(UsbChangeError::Pending));
            channels.registered(2);
            assert_eq!(apply.join().unwrap(), Ok(()));
        });
        // A failed addition must not uncheck a working device.
        let add = live.apply(
            vec!["ONE".into(), "TWO".into()],
            &manager,
            false,
            |_, _, _| Err(UsbChangeError::Busy),
            Duration::ZERO,
        );
        assert_eq!(add, Err(UsbChangeError::Busy));
        assert_eq!(live.current().unwrap(), ["ONE"]);
        live.change(UsbRedirectionConfig::default()).unwrap();
        let close = rx
            .recv_timeout(Duration::from_secs(1))
            .unwrap()
            .into_current()
            .unwrap();
        assert!(matches!(
            close,
            UrbdrcEventKind::CloseChannel { channel_id: 2 }
        ));
        assert!(live.current().unwrap().is_empty());
        assert!(shared.state().redirected.is_empty());
    }

    #[test]
    fn unconfirmed_device_is_released_on_timeout() {
        let live = LiveUsb::default();
        let (tx, rx) = mpsc::channel();
        let (_listener, channels) = ready(&live, Arc::new(move |event| tx.send(event).unwrap()));
        let result = live.apply(
            vec!["ONE".into()],
            &channels.manager,
            false,
            |_, _, _| Ok(vec![("ONE".into(), Box::new(TestDevice))]),
            Duration::ZERO,
        );
        assert_eq!(result, Err(UsbChangeError::Timeout));
        let event = rx
            .recv_timeout(Duration::from_secs(1))
            .unwrap()
            .into_current()
            .unwrap();
        let UrbdrcEventKind::AddVirtualChannel { announcement, .. } = event else {
            panic!()
        };
        assert!(announcement.is_unplugged());
        assert!(
            channels
                .manager
                .upgrade()
                .unwrap()
                .state()
                .redirected
                .is_empty()
        );
        channels.closed(1, true);
        assert_eq!(live.current(), Err(UsbChangeError::Unavailable));
    }
}

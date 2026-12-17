use crate::domain::tunnel::{
    transition_tunnel_state, tunnel_requires_local_port_check, validate_tunnel_profile,
    TunnelError, TunnelProfile, TunnelState,
};
use crate::infrastructure::tunnel::bind_listeners;
use std::collections::BTreeMap;
use std::net::TcpListener;
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

pub const DEFAULT_TUNNEL_AUTOMATIC_RECONNECT_ATTEMPTS: usize = 10;

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct TunnelRuntimeStatus {
    pub profile_id: String,
    pub state: TunnelState,
    pub message: String,
}

pub trait TunnelChannel {
    fn start(&self, profile: &TunnelProfile) -> Result<(), TunnelError>;
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TunnelRuntimeTick {
    pub accepted_connections: usize,
    pub active_connections: usize,
    pub client_to_remote_bytes: u64,
    pub remote_to_client_bytes: u64,
}

impl TunnelRuntimeTick {
    fn summary(&self) -> String {
        format!(
            "running accepted={} active={} client_to_remote_bytes={} remote_to_client_bytes={}",
            self.accepted_connections,
            self.active_connections,
            self.client_to_remote_bytes,
            self.remote_to_client_bytes
        )
    }
}

pub trait ManagedTunnelWorker {
    fn poll_once(&mut self) -> Result<TunnelRuntimeTick, TunnelError>;
}

struct ManagedTunnel<W> {
    profile: TunnelProfile,
    worker: W,
    last_desktop_activity: Option<Instant>,
}

impl<W> ManagedTunnel<W> {
    fn new(profile: TunnelProfile, worker: W) -> Self {
        Self { profile, worker, last_desktop_activity: None }
    }

    fn desktop_active(&self) -> bool {
        self.last_desktop_activity
            .is_some_and(|time| time.elapsed() < Duration::from_millis(50))
    }
}

struct PendingTunnelReconnect {
    profile_id: String,
    attempt: usize,
    max_attempts: usize,
    last_error: TunnelError,
}

impl PendingTunnelReconnect {
    fn status(&self) -> TunnelRuntimeStatus {
        TunnelRuntimeStatus {
            profile_id: self.profile_id.clone(),
            state: TunnelState::Starting,
            message: format!(
                "reconnecting attempt={} max_attempts={} last_error={}",
                self.attempt, self.max_attempts, self.last_error
            ),
        }
    }
}

pub struct TunnelRuntimeManager<W: ManagedTunnelWorker> {
    workers: BTreeMap<String, ManagedTunnel<W>>,
    // Desktop routes retain their listener while replacing the SSH worker.
    desktop_listeners: BTreeMap<String, (TunnelProfile, Arc<TcpListener>)>,
    retired_desktop_listeners: Vec<Weak<TcpListener>>,
    reconnecting: BTreeMap<String, PendingTunnelReconnect>,
    starting: BTreeMap<String, u64>,
    next_start_generation: u64,
    max_automatic_reconnect_attempts: usize,
}

impl<W: ManagedTunnelWorker> TunnelRuntimeManager<W> {
    pub fn new() -> Self {
        Self {
            workers: BTreeMap::new(),
            desktop_listeners: BTreeMap::new(),
            retired_desktop_listeners: Vec::new(),
            reconnecting: BTreeMap::new(),
            starting: BTreeMap::new(),
            next_start_generation: 0,
            max_automatic_reconnect_attempts: DEFAULT_TUNNEL_AUTOMATIC_RECONNECT_ATTEMPTS,
        }
    }

    pub fn set_max_automatic_reconnect_attempts(&mut self, max_attempts: usize) {
        self.max_automatic_reconnect_attempts = max_attempts;
    }

    pub fn active_count(&self) -> usize {
        self.workers.len()
    }

    pub fn active_profile_ids(&self) -> Vec<String> {
        self.workers.keys().cloned().collect()
    }

    pub fn has_active_profile(&self, profile_id: &str) -> bool {
        self.workers.contains_key(profile_id)
    }

    pub(crate) fn reserve_desktop_listener(&mut self, profile: TunnelProfile, listener: TcpListener) {
        self.desktop_listeners.insert(profile.id.clone(), (profile, Arc::new(listener)));
    }

    pub(crate) fn desktop_listener(&self, profile_id: &str) -> Option<&(TunnelProfile, Arc<TcpListener>)> {
        self.desktop_listeners.get(profile_id)
    }

    pub(crate) fn has_pending_pump_work(&self) -> bool {
        !self.workers.is_empty() || !self.desktop_listeners.is_empty() || !self.retired_desktop_listeners.is_empty()
    }

    /// Retain the port while an adapter can still dial it, but never let an
    /// offline or retired listener queue connections for a future SSH worker.
    pub(crate) fn reject_pending_desktop_clients(&mut self) {
        for (id, (_, listener)) in &self.desktop_listeners {
            if !self.workers.contains_key(id) {
                let _ = Self::drain_desktop_backlog(listener);
            }
        }
        self.retired_desktop_listeners.retain(|weak| {
            let Some(listener) = weak.upgrade() else { return false };
            let _ = Self::drain_desktop_backlog(&listener);
            true
        });
    }

    pub(crate) fn drain_desktop_backlog(listener: &TcpListener) -> std::io::Result<()> {
        use std::io::{Error, ErrorKind};
        // Bound time spent under the shared runtime lock, even if another
        // local process keeps connecting faster than the queue can be drained.
        for _ in 0..256 {
            match listener.accept() {
                Ok((stream, _)) => drop(stream),
                Err(error) if error.kind() == ErrorKind::WouldBlock => return Ok(()),
                Err(error) if matches!(error.kind(), ErrorKind::Interrupted | ErrorKind::ConnectionAborted) => continue,
                Err(error) => return Err(error),
            }
        }
        Err(Error::new(ErrorKind::WouldBlock, "desktop listener backlog still busy"))
    }

    /// Reserve a profile before doing network work outside the manager lock.
    /// This prevents duplicate SSH sessions while keeping other tunnels
    /// responsive during a slow authentication or port-forward request.
    pub fn reserve_start(&mut self, profile_id: &str) -> Option<u64> {
        if self.has_active_profile(profile_id) || self.starting.contains_key(profile_id) {
            return None;
        }
        // A user-initiated start, or the UI's scheduled retry, supersedes the
        // stale reconnect marker. The actual network operation runs outside
        // this lock and is now protected by `starting`.
        self.reconnecting.remove(profile_id);
        self.next_start_generation = self.next_start_generation.saturating_add(1);
        let generation = self.next_start_generation;
        self.starting.insert(profile_id.to_string(), generation);
        Some(generation)
    }

    pub fn is_starting(&self, profile_id: &str) -> bool {
        self.starting.contains_key(profile_id)
    }

    pub fn cancel_start(&mut self, profile_id: &str, generation: u64) {
        if self.starting.get(profile_id).copied() == Some(generation) {
            self.starting.remove(profile_id);
        }
    }

    pub fn complete_start(
        &mut self,
        profile: TunnelProfile,
        worker: W,
        generation: u64,
    ) -> TunnelRuntimeStatus {
        let profile_id = profile.id.clone();
        if self.starting.get(&profile_id).copied() != Some(generation) {
            return TunnelRuntimeStatus {
                profile_id,
                state: TunnelState::Stopped,
                message: "start_cancelled".to_string(),
            };
        }
        self.starting.remove(&profile_id);
        self.reconnecting.remove(&profile_id);
        self.workers
            .insert(profile_id.clone(), ManagedTunnel::new(profile, worker));
        Self::running_status(profile_id)
    }

    pub fn register(&mut self, profile: TunnelProfile, worker: W) -> TunnelRuntimeStatus {
        let profile_id = profile.id.clone();
        if self.has_active_profile(&profile_id) {
            return Self::running_status(profile_id);
        }
        self.reconnecting.remove(&profile_id);
        self.workers
            .insert(profile_id.clone(), ManagedTunnel::new(profile, worker));
        Self::running_status(profile_id)
    }

    fn running_status(profile_id: String) -> TunnelRuntimeStatus {
        TunnelRuntimeStatus {
            profile_id,
            state: TunnelState::Running,
            message: "running".to_string(),
        }
    }

    pub fn poll(&mut self, profile_id: String) -> Result<TunnelRuntimeStatus, TunnelError> {
        let Some(managed) = self.workers.get_mut(&profile_id) else {
            if self.starting.contains_key(&profile_id) {
                return Ok(TunnelRuntimeStatus {
                    profile_id,
                    state: TunnelState::Starting,
                    message: "starting".to_string(),
                });
            }
            if let Some(pending) = self.reconnecting.get(&profile_id) {
                return Ok(pending.status());
            }
            return Ok(TunnelRuntimeStatus {
                profile_id,
                state: TunnelState::Stopped,
                message: "not_running".to_string(),
            });
        };

        match managed.worker.poll_once() {
            Ok(tick) => {
                if (tick.accepted_connections > 0
                    || tick.client_to_remote_bytes > 0
                    || tick.remote_to_client_bytes > 0)
                    && self.desktop_listeners.contains_key(&profile_id)
                {
                    managed.last_desktop_activity = Some(Instant::now());
                }
                Ok(TunnelRuntimeStatus {
                    profile_id,
                    state: TunnelState::Running,
                    message: tick.summary(),
                })
            }
            Err(error) => {
                let profile_id = managed.profile.id.clone();
                self.workers.remove(&profile_id);
                if self.max_automatic_reconnect_attempts > 0 {
                    let pending = PendingTunnelReconnect {
                        profile_id: profile_id.clone(),
                        attempt: 1,
                        max_attempts: self.max_automatic_reconnect_attempts,
                        last_error: error,
                    };
                    let status = pending.status();
                    self.reconnecting.insert(profile_id, pending);
                    return Ok(status);
                }
                Ok(TunnelRuntimeStatus {
                    profile_id,
                    state: TunnelState::Failed,
                    message: error.to_string(),
                })
            }
        }
    }

    // A VNC frame needs a round trip. Two 25 ms polls per update would
    // throttle even a loopback desktop to 20 FPS. Only accelerate the
    // dedicated desktop workers, and back off again after a quiet interval.
    pub(crate) fn pump_desktops(&mut self) {
        let ids: Vec<_> = self.workers.values()
            .filter(|worker| worker.desktop_active())
            .map(|worker| worker.profile.id.clone())
            .collect();
        for id in ids {
            let _ = self.poll(id);
        }
    }

    pub(crate) fn desktop_active(&self) -> bool {
        self.workers.values().any(ManagedTunnel::desktop_active)
    }

    pub fn poll_all(&mut self) -> Result<Vec<TunnelRuntimeStatus>, TunnelError> {
        let profile_ids = self.active_profile_ids();
        let mut statuses = Vec::with_capacity(profile_ids.len());
        for profile_id in profile_ids {
            statuses.push(self.poll(profile_id)?);
        }
        Ok(statuses)
    }

    pub fn stop(&mut self, profile_id: String) -> Result<TunnelRuntimeStatus, TunnelError> {
        self.workers.remove(&profile_id);
        if let Some((_, listener)) = self.desktop_listeners.remove(&profile_id) {
            // A lease may outlive Stop while a native adapter is being launched.
            // Keep rejecting on this socket until that adapter can no longer dial.
            if Arc::strong_count(&listener) > 1 {
                self.retired_desktop_listeners.push(Arc::downgrade(&listener));
            }
        }
        self.reconnecting.remove(&profile_id);
        self.starting.remove(&profile_id);
        Ok(TunnelRuntimeStatus {
            profile_id,
            state: TunnelState::Stopped,
            message: "stopped".to_string(),
        })
    }
}

impl<W: ManagedTunnelWorker> Default for TunnelRuntimeManager<W> {
    fn default() -> Self {
        Self::new()
    }
}

pub struct TunnelPumpSignal {
    marker: Mutex<u64>,
    changed: Condvar,
}

impl TunnelPumpSignal {
    pub fn new() -> Self {
        Self {
            marker: Mutex::new(0),
            changed: Condvar::new(),
        }
    }

    pub fn marker(&self) -> u64 {
        *self.marker.lock().expect("tunnel pump marker lock")
    }

    pub fn notify(&self) -> u64 {
        let mut marker = self.marker.lock().expect("tunnel pump marker lock");
        *marker = marker.saturating_add(1);
        let observed = *marker;
        self.changed.notify_all();
        observed
    }

    pub fn wait_for_next_tick(
        &self,
        observed_marker: u64,
        has_active_workers: bool,
        active_wait: Duration,
    ) -> u64 {
        let mut marker = self.marker.lock().expect("tunnel pump marker lock");
        if *marker != observed_marker {
            return *marker;
        }

        if has_active_workers {
            let (guard, _) = self
                .changed
                .wait_timeout_while(marker, active_wait, |current| *current == observed_marker)
                .expect("tunnel pump condvar wait");
            return *guard;
        }

        while *marker == observed_marker {
            marker = self.changed.wait(marker).expect("tunnel pump condvar wait");
        }
        *marker
    }
}

impl Default for TunnelPumpSignal {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum MockTunnelOutcome {
    Started,
    LocalPortInUse,
    SshFailed,
}

pub struct MockTunnelChannel {
    outcome: MockTunnelOutcome,
}

impl MockTunnelChannel {
    pub fn new(outcome: MockTunnelOutcome) -> Self {
        Self { outcome }
    }
}

impl TunnelChannel for MockTunnelChannel {
    fn start(&self, _profile: &TunnelProfile) -> Result<(), TunnelError> {
        match self.outcome {
            MockTunnelOutcome::Started => Ok(()),
            MockTunnelOutcome::LocalPortInUse => Err(TunnelError::LocalPortInUse),
            MockTunnelOutcome::SshFailed => Err(TunnelError::SshFailed),
        }
    }
}

pub fn start_tunnel<C: TunnelChannel>(
    profile: TunnelProfile,
    channel: &C,
) -> Result<TunnelRuntimeStatus, TunnelError> {
    validate_tunnel_profile(profile.clone())?;
    let starting = transition_tunnel_state(TunnelState::Stopped, "start")?;
    channel.start(&profile)?;
    let running = transition_tunnel_state(starting, "ready")?;

    Ok(TunnelRuntimeStatus {
        profile_id: profile.id,
        state: running,
        message: "running".to_string(),
    })
}

pub fn start_managed_tunnel_worker<W, F>(
    manager: &mut TunnelRuntimeManager<W>,
    profile: TunnelProfile,
    open_worker: F,
) -> Result<TunnelRuntimeStatus, TunnelError>
where
    W: ManagedTunnelWorker,
    F: FnOnce(&TunnelProfile) -> Result<W, TunnelError>,
{
    validate_tunnel_profile(profile.clone())?;
    if manager.has_active_profile(&profile.id) {
        return Ok(TunnelRuntimeStatus {
            profile_id: profile.id,
            state: TunnelState::Running,
            message: "running".to_string(),
        });
    }
    check_tunnel_local_port_available(profile.clone())?;
    let worker = open_worker(&profile)?;
    Ok(manager.register(profile, worker))
}

pub fn stop_tunnel(state: TunnelState) -> Result<TunnelState, TunnelError> {
    transition_tunnel_state(state, "stop")
}

pub(crate) fn local_bind_error(error: std::io::Error) -> TunnelError {
    match error.kind() {
        std::io::ErrorKind::AddrInUse => TunnelError::LocalPortInUse,
        _ => TunnelError::LocalBindFailed,
    }
}

pub fn check_tunnel_local_port_available(profile: TunnelProfile) -> Result<(), TunnelError> {
    validate_tunnel_profile(profile.clone())?;
    if !tunnel_requires_local_port_check(&profile) {
        return Ok(());
    }

    bind_listeners(&profile.local_host, profile.local_port)
        .map(|_| ())
        .map_err(local_bind_error)
}

#[cfg(test)]
mod tunnel_port_preflight_tests {
    use super::check_tunnel_local_port_available;
    use crate::domain::tunnel::{TunnelError, TunnelKind, TunnelProfile};
    use std::net::TcpListener;

    fn profile(kind: TunnelKind, local_port: u16) -> TunnelProfile {
        TunnelProfile {
            id: "tun_preflight".to_string(),
            kind,
            local_host: "127.0.0.1".to_string(),
            local_port,
            remote_host: "127.0.0.1".to_string(),
            remote_port: 5432,
        }
    }

    #[test]
    fn localhost_cannot_fall_back_to_other_family_when_a_loopback_port_is_taken() {
        use crate::infrastructure::tunnel::libssh2_channel::TcpTunnelClientAcceptor;
        use std::net::ToSocketAddrs;
        let addresses: std::collections::BTreeSet<_> =
            ("localhost", 0).to_socket_addrs().unwrap().collect();
        for address in addresses {
            let occupied = TcpListener::bind(address).unwrap();
            let port = occupied.local_addr().unwrap().port();
            let mut target = profile(TunnelKind::Dynamic, port);
            target.local_host = "localhost".into();
            assert_eq!(
                check_tunnel_local_port_available(target),
                Err(TunnelError::LocalPortInUse)
            );
            assert_eq!(
                TcpTunnelClientAcceptor::bind("localhost", port)
                    .err()
                    .unwrap()
                    .kind(),
                std::io::ErrorKind::AddrInUse
            );
        }
    }

    #[test]
    fn unavailable_listen_address_is_not_a_port_collision() {
        let mut profile = profile(TunnelKind::Local, 12345);
        profile.local_host = "192.0.2.254".to_string();
        assert_eq!(
            check_tunnel_local_port_available(profile),
            Err(TunnelError::LocalBindFailed)
        );
    }

    #[test]
    fn reports_local_port_in_use_for_local_tunnel() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fixture port");
        let port = listener.local_addr().expect("fixture address").port();

        let error = check_tunnel_local_port_available(profile(TunnelKind::Local, port))
            .expect_err("port in use");

        assert_eq!(error, TunnelError::LocalPortInUse);
    }

    #[test]
    fn skips_local_port_preflight_for_remote_tunnel() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fixture port");
        let port = listener.local_addr().expect("fixture address").port();

        check_tunnel_local_port_available(profile(TunnelKind::Remote, port))
            .expect("remote tunnel does not bind local listener");
    }

    #[test]
    fn accepts_available_dynamic_tunnel_port() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fixture port");
        let port = listener.local_addr().expect("fixture address").port();
        drop(listener);

        check_tunnel_local_port_available(profile(TunnelKind::Dynamic, port))
            .expect("available local port");
    }
}

#[cfg(test)]
mod tunnel_runtime_manager_tests {
    use super::{
        start_managed_tunnel_worker, ManagedTunnelWorker, TunnelRuntimeManager, TunnelRuntimeTick,
    };
    use crate::domain::tunnel::{TunnelError, TunnelKind, TunnelProfile, TunnelState};
    use std::cell::RefCell;
    use std::collections::VecDeque;
    use std::net::TcpListener;
    use std::sync::{Arc, Barrier};
    use std::time::{Duration, Instant};

    #[test]
    fn manager_registers_worker_and_polls_runtime_tick() {
        let mut manager: TunnelRuntimeManager<FakeManagedTunnelWorker> =
            TunnelRuntimeManager::new();
        let status = manager.register(
            profile(),
            FakeManagedTunnelWorker::with_ticks(vec![TunnelRuntimeTick {
                accepted_connections: 1,
                active_connections: 1,
                client_to_remote_bytes: 12,
                remote_to_client_bytes: 8,
            }]),
        );

        let polled = manager
            .poll("tun_runtime".to_string())
            .expect("poll tunnel");

        assert_eq!(status.state, TunnelState::Running);
        assert_eq!(polled.state, TunnelState::Running);
        assert_eq!(manager.active_count(), 1);
        assert!(polled.message.contains("accepted=1"));
        assert!(polled.message.contains("active=1"));
        assert!(polled.message.contains("client_to_remote_bytes=12"));
        assert!(polled.message.contains("remote_to_client_bytes=8"));
    }

    #[test]
    fn desktop_pump_only_accelerates_dedicated_routes_while_transferring() {
        let mut manager = TunnelRuntimeManager::new();
        let traffic = TunnelRuntimeTick {
            remote_to_client_bytes: 42,
            ..Default::default()
        };
        let regular = profile();
        manager.register(regular.clone(), FakeManagedTunnelWorker::with_ticks(vec![traffic; 2]));
        for id in ["active", "idle"] {
            let desktop = TunnelProfile { id: id.into(), ..profile() };
            let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
            manager.reserve_desktop_listener(desktop.clone(), listener);
            manager.register(desktop, FakeManagedTunnelWorker::with_ticks(vec![
                TunnelRuntimeTick::default(),
                traffic,
                TunnelRuntimeTick { active_connections: 1, ..Default::default() },
            ]));
        }
        manager.poll_all().unwrap();
        assert!(!manager.desktop_active());
        manager.poll("active".into()).unwrap();
        assert!(manager.desktop_active());
        manager.pump_desktops();
        assert!(manager.workers["active"].worker.ticks.is_empty());
        manager.workers.get_mut("active").unwrap().last_desktop_activity =
            Some(Instant::now() - Duration::from_millis(80));
        assert!(!manager.desktop_active());
        for id in [regular.id, "idle".into()] {
            assert!(manager.poll(id).unwrap().message.contains("remote_to_client_bytes=42"));
        }
    }

    #[test]
    fn manager_stop_removes_worker_and_returns_stopped_status() {
        let mut manager: TunnelRuntimeManager<FakeManagedTunnelWorker> =
            TunnelRuntimeManager::new();
        manager.register(profile(), FakeManagedTunnelWorker::new());

        let status = manager
            .stop("tun_runtime".to_string())
            .expect("stop tunnel");

        assert_eq!(status.profile_id, "tun_runtime");
        assert_eq!(status.state, TunnelState::Stopped);
        assert_eq!(status.message, "stopped");
        assert_eq!(manager.active_count(), 0);
    }

    #[test]
    fn manager_reserves_start_without_blocking_other_profiles_and_cancels_cleanly() {
        let mut manager: TunnelRuntimeManager<FakeManagedTunnelWorker> =
            TunnelRuntimeManager::new();
        let slow_generation = manager.reserve_start("tun_slow").expect("reserve slow");
        assert!(manager.is_starting("tun_slow"));
        assert!(manager.reserve_start("tun_slow").is_none());
        assert!(manager.reserve_start("tun_other").is_some());

        manager.cancel_start("tun_slow", slow_generation);
        assert!(!manager.is_starting("tun_slow"));
        assert!(manager.reserve_start("tun_slow").is_some());
    }

    #[test]
    fn manager_stop_cancels_in_flight_start_and_discards_late_worker() {
        let mut manager: TunnelRuntimeManager<FakeManagedTunnelWorker> =
            TunnelRuntimeManager::new();
        let generation = manager.reserve_start("tun_runtime").expect("reserve start");
        let stopped = manager
            .stop("tun_runtime".to_string())
            .expect("stop in-flight tunnel");
        let completed =
            manager.complete_start(profile(), FakeManagedTunnelWorker::new(), generation);

        assert_eq!(stopped.state, TunnelState::Stopped);
        assert_eq!(completed.state, TunnelState::Stopped);
        assert_eq!(completed.message, "start_cancelled");
        assert_eq!(manager.active_count(), 0);
    }

    #[test]
    fn completed_handshake_can_reconnect_after_worker_disconnects() {
        let mut manager = TunnelRuntimeManager::new();
        let id = profile().id;
        let generation = manager.reserve_start(&id).unwrap();
        manager.complete_start(
            profile(),
            FakeManagedTunnelWorker::with_errors(vec![TunnelError::SshFailed]),
            generation,
        );
        manager.poll_all().unwrap();
        assert!(manager
            .poll(id.clone())
            .unwrap()
            .message
            .starts_with("reconnecting"));
        let replacement = manager.reserve_start(&id).expect("replacement handshake");
        assert_eq!(
            manager
                .complete_start(profile(), FakeManagedTunnelWorker::new(), replacement)
                .state,
            TunnelState::Running
        );
    }

    #[test]
    fn manager_old_start_failure_cannot_cancel_new_generation() {
        let mut manager: TunnelRuntimeManager<FakeManagedTunnelWorker> =
            TunnelRuntimeManager::new();
        let old = manager.reserve_start("tun_runtime").expect("old reserve");
        manager.stop("tun_runtime".to_string()).expect("stop old");
        let current = manager.reserve_start("tun_runtime").expect("new reserve");

        manager.cancel_start("tun_runtime", old);
        assert!(manager.is_starting("tun_runtime"));
        assert_eq!(
            manager.poll("tun_runtime".to_string()).expect("poll").state,
            TunnelState::Starting
        );

        let completed = manager.complete_start(profile(), FakeManagedTunnelWorker::new(), current);
        assert_eq!(completed.state, TunnelState::Running);
        assert!(manager.has_active_profile("tun_runtime"));
    }

    #[test]
    fn manager_old_start_success_cannot_replace_new_generation() {
        let mut manager: TunnelRuntimeManager<FakeManagedTunnelWorker> =
            TunnelRuntimeManager::new();
        let old = manager.reserve_start("tun_runtime").expect("old reserve");
        manager.stop("tun_runtime".to_string()).expect("stop old");
        let current = manager.reserve_start("tun_runtime").expect("new reserve");

        let stale = manager.complete_start(profile(), FakeManagedTunnelWorker::new(), old);
        assert_eq!(stale.state, TunnelState::Stopped);
        assert_eq!(
            manager.poll("tun_runtime".to_string()).expect("poll").state,
            TunnelState::Starting
        );

        let completed = manager.complete_start(profile(), FakeManagedTunnelWorker::new(), current);
        assert_eq!(completed.state, TunnelState::Running);
    }

    #[test]
    fn manager_poll_failure_marks_runtime_reconnecting_and_removes_worker() {
        let mut manager = TunnelRuntimeManager::new();
        manager.register(
            profile(),
            FakeManagedTunnelWorker::with_errors(vec![TunnelError::SshFailed]),
        );

        let status = manager
            .poll("tun_runtime".to_string())
            .expect("failed status is reportable");

        assert_eq!(status.profile_id, "tun_runtime");
        assert_eq!(status.state, TunnelState::Starting);
        assert!(status.message.contains("reconnecting attempt=1"));
        assert!(status.message.contains("max_attempts=10"));
        assert!(status.message.contains("SSH 隧道失败"));
        assert_eq!(manager.active_count(), 0);

        let pending = manager
            .poll("tun_runtime".to_string())
            .expect("pending reconnect status is reportable");
        assert_eq!(pending.state, TunnelState::Starting);
        assert!(pending.message.contains("reconnecting attempt=1"));
    }

    #[test]
    fn manager_stop_after_poll_failure_clears_pending_reconnect() {
        let mut manager = TunnelRuntimeManager::new();
        manager.register(
            profile(),
            FakeManagedTunnelWorker::with_errors(vec![TunnelError::SshFailed]),
        );
        let failed = manager
            .poll("tun_runtime".to_string())
            .expect("failed poll schedules reconnect");
        assert_eq!(failed.state, TunnelState::Starting);

        let stopped = manager
            .stop("tun_runtime".to_string())
            .expect("manual stop clears reconnect");
        let polled_after_stop = manager
            .poll("tun_runtime".to_string())
            .expect("poll stopped tunnel");

        assert_eq!(stopped.state, TunnelState::Stopped);
        assert_eq!(polled_after_stop.state, TunnelState::Stopped);
        assert_eq!(polled_after_stop.message, "not_running");
    }

    #[test]
    fn manager_poll_failure_respects_configured_zero_automatic_retries() {
        let mut manager = TunnelRuntimeManager::new();
        manager.set_max_automatic_reconnect_attempts(0);
        manager.register(
            profile(),
            FakeManagedTunnelWorker::with_errors(vec![TunnelError::SshFailed]),
        );

        let status = manager
            .poll("tun_runtime".to_string())
            .expect("failed status is reportable");

        assert_eq!(status.profile_id, "tun_runtime");
        assert_eq!(status.state, TunnelState::Failed);
        assert_eq!(status.message, "SSH 隧道失败");
        assert_eq!(manager.active_count(), 0);
    }

    #[test]
    fn manager_poll_all_drives_workers_and_removes_failed_tunnels() {
        let mut manager = TunnelRuntimeManager::new();
        let mut first = profile();
        first.id = "tun_first".to_string();
        let mut second = profile();
        second.id = "tun_second".to_string();
        manager.register(
            first,
            FakeManagedTunnelWorker::with_ticks(vec![TunnelRuntimeTick {
                accepted_connections: 1,
                active_connections: 1,
                client_to_remote_bytes: 4,
                remote_to_client_bytes: 2,
            }]),
        );
        manager.register(
            second,
            FakeManagedTunnelWorker::with_errors(vec![TunnelError::SshFailed]),
        );

        let statuses = manager.poll_all().expect("poll all tunnels");

        assert_eq!(statuses.len(), 2);
        assert!(
            statuses
                .iter()
                .any(|status| status.profile_id == "tun_first"
                    && status.state == TunnelState::Running)
        );
        assert!(statuses
            .iter()
            .any(|status| status.profile_id == "tun_second"
                && status.state == TunnelState::Starting
                && status.message.contains("reconnecting attempt=1")));
        assert_eq!(manager.active_profile_ids(), vec!["tun_first".to_string()]);
    }

    #[test]
    fn pump_signal_wakes_inactive_waiters_without_timeout_polling() {
        let signal = Arc::new(super::TunnelPumpSignal::new());
        let marker = signal.marker();
        let ready = Arc::new(Barrier::new(2));
        let waiter_signal = Arc::clone(&signal);
        let waiter_ready = Arc::clone(&ready);
        let waiter = std::thread::spawn(move || {
            waiter_ready.wait();
            let started_at = Instant::now();
            let observed = waiter_signal.wait_for_next_tick(marker, false, Duration::from_secs(60));
            (observed, started_at.elapsed())
        });

        ready.wait();
        std::thread::sleep(Duration::from_millis(10));
        signal.notify();
        let (observed, elapsed) = waiter.join().expect("waiter thread");

        assert!(observed > marker);
        assert!(elapsed < Duration::from_millis(500));
    }

    #[test]
    fn pump_signal_uses_bounded_wait_when_workers_are_active() {
        let signal = super::TunnelPumpSignal::new();
        let marker = signal.marker();
        let started_at = Instant::now();

        let observed = signal.wait_for_next_tick(marker, true, Duration::from_millis(10));

        assert_eq!(observed, marker);
        assert!(started_at.elapsed() >= Duration::from_millis(10));
    }

    #[test]
    fn start_managed_worker_registers_after_preflight_and_open_success() {
        let mut manager = TunnelRuntimeManager::new();

        let status = start_managed_tunnel_worker(&mut manager, profile(), |_profile| {
            Ok(FakeManagedTunnelWorker::with_ticks(vec![
                TunnelRuntimeTick {
                    accepted_connections: 0,
                    active_connections: 0,
                    client_to_remote_bytes: 0,
                    remote_to_client_bytes: 0,
                },
            ]))
        })
        .expect("start tunnel worker");

        assert_eq!(status.profile_id, "tun_runtime");
        assert_eq!(status.state, TunnelState::Running);
        assert_eq!(manager.active_count(), 1);
    }

    #[test]
    fn start_managed_worker_ignores_duplicate_active_profile_without_replacing_worker() {
        let mut manager = TunnelRuntimeManager::new();
        manager.register(
            remote_profile(),
            FakeManagedTunnelWorker::with_ticks(vec![TunnelRuntimeTick {
                accepted_connections: 1,
                active_connections: 1,
                client_to_remote_bytes: 12,
                remote_to_client_bytes: 8,
            }]),
        );
        let opened_profiles = RefCell::new(Vec::new());

        let status = start_managed_tunnel_worker(&mut manager, remote_profile(), |profile| {
            opened_profiles.borrow_mut().push(profile.id.clone());
            Ok(FakeManagedTunnelWorker::with_ticks(vec![
                TunnelRuntimeTick {
                    accepted_connections: 99,
                    active_connections: 99,
                    client_to_remote_bytes: 99,
                    remote_to_client_bytes: 99,
                },
            ]))
        })
        .expect("duplicate active tunnel start is idempotent");
        let polled = manager
            .poll("tun_runtime".to_string())
            .expect("poll original worker");

        assert_eq!(status.profile_id, "tun_runtime");
        assert_eq!(status.state, TunnelState::Running);
        assert_eq!(opened_profiles.into_inner(), Vec::<String>::new());
        assert_eq!(manager.active_count(), 1);
        assert!(polled.message.contains("accepted=1"));
        assert!(polled.message.contains("client_to_remote_bytes=12"));
    }

    #[test]
    fn start_managed_worker_does_not_register_after_open_failure() {
        let mut manager: TunnelRuntimeManager<FakeManagedTunnelWorker> =
            TunnelRuntimeManager::new();
        let opened_profiles = RefCell::new(Vec::new());

        let error = start_managed_tunnel_worker(&mut manager, remote_profile(), |profile| {
            opened_profiles.borrow_mut().push(profile.id.clone());
            Err(TunnelError::SshFailed)
        })
        .expect_err("open failure");

        assert_eq!(error, TunnelError::SshFailed);
        assert_eq!(
            opened_profiles.into_inner(),
            vec!["tun_runtime".to_string()]
        );
        assert_eq!(manager.active_count(), 0);
    }

    fn profile() -> TunnelProfile {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fixture port");
        let local_port = listener.local_addr().expect("fixture address").port();
        drop(listener);

        TunnelProfile {
            id: "tun_runtime".to_string(),
            kind: TunnelKind::Local,
            local_host: "127.0.0.1".to_string(),
            local_port,
            remote_host: "db.internal".to_string(),
            remote_port: 5432,
        }
    }

    fn remote_profile() -> TunnelProfile {
        TunnelProfile {
            id: "tun_runtime".to_string(),
            kind: TunnelKind::Remote,
            local_host: "127.0.0.1".to_string(),
            local_port: 15432,
            remote_host: "db.internal".to_string(),
            remote_port: 5432,
        }
    }

    struct FakeManagedTunnelWorker {
        ticks: VecDeque<TunnelRuntimeTick>,
        errors: VecDeque<TunnelError>,
    }

    impl FakeManagedTunnelWorker {
        fn new() -> Self {
            Self {
                ticks: VecDeque::new(),
                errors: VecDeque::new(),
            }
        }

        fn with_ticks(ticks: Vec<TunnelRuntimeTick>) -> Self {
            Self {
                ticks: ticks.into(),
                errors: VecDeque::new(),
            }
        }

        fn with_errors(errors: Vec<TunnelError>) -> Self {
            Self {
                ticks: VecDeque::new(),
                errors: errors.into(),
            }
        }
    }

    impl ManagedTunnelWorker for FakeManagedTunnelWorker {
        fn poll_once(&mut self) -> Result<TunnelRuntimeTick, TunnelError> {
            if let Some(error) = self.errors.pop_front() {
                return Err(error);
            }
            Ok(self.ticks.pop_front().unwrap_or_default())
        }
    }
}

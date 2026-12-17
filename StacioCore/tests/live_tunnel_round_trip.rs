use stacio_core::domain::ssh::{SshAuthMethod, SshAuthSecret, SshConnectionConfig};
use stacio_core::domain::tunnel::{TunnelError, TunnelKind, TunnelProfile, TunnelState};
use stacio_core::{
    acquire_desktop_forward, close_live_tunnel_runtime, connect_desktop_forward,
    poll_live_tunnel_runtime, probe_live_ssh_host_key, reserve_desktop_forward,
    start_live_local_tunnel_runtime,
};
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::PathBuf;
use std::time::Duration;

fn accept_target(listener: &TcpListener) -> TcpStream {
    listener.set_nonblocking(true).unwrap();
    let timeout = Duration::from_secs(5);
    let deadline = std::time::Instant::now() + timeout;
    loop {
        match listener.accept() {
            Ok((socket, _)) => {
                socket.set_nonblocking(false).unwrap();
                socket.set_read_timeout(Some(timeout)).unwrap();
                return socket;
            }
            Err(e)
                if e.kind() == std::io::ErrorKind::WouldBlock
                    && std::time::Instant::now() < deadline =>
            {
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(e) => panic!("forwarded connection did not reach target: {e}"),
        }
    }
}

// Run against the disposable loopback sshd fixture, never a production host.
#[test]
#[ignore = "requires STACIO_TUNNEL_FIXTURE_DIR with a loopback sshd, port and client key"]
fn live_remote_tunnel_survives_idle_and_forwards_bytes() {
    let (config, secret, fingerprint) = fixture_context("port");
    let target = TcpListener::bind("127.0.0.1:0").unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let profile = TunnelProfile {
        id: "loopback_remote_round_trip".into(),
        kind: TunnelKind::Remote,
        local_host: "127.0.0.1".into(),
        local_port: target.local_addr().unwrap().port(),
        remote_host: "127.0.0.1".into(),
        remote_port: reserved.local_addr().unwrap().port(),
    };
    drop(reserved);
    let start = start_live_local_tunnel_runtime(config, secret, fingerprint, profile.clone())
        .expect("start real remote listener");
    assert_eq!(start.state, TunnelState::Running);
    let result = std::panic::catch_unwind(|| {
        std::thread::sleep(Duration::from_millis(150));
        assert_eq!(
            poll_live_tunnel_runtime(profile.id.clone()).unwrap().state,
            TunnelState::Running,
            "empty remote accept queue must not stop the listener"
        );
        let mut client = TcpStream::connect(("127.0.0.1", profile.remote_port)).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        client.write_all(b"forward-request").unwrap();
        let mut local = accept_target(&target);
        let mut request = [0; 15];
        local.read_exact(&mut request).unwrap();
        assert_eq!(&request, b"forward-request");
        local.write_all(b"forward-response").unwrap();
        let mut response = [0; 16];
        client.read_exact(&mut response).unwrap();
        assert_eq!(&response, b"forward-response");
    });
    close_live_tunnel_runtime(profile.id).unwrap();
    if let Err(error) = result {
        std::panic::resume_unwind(error);
    }
}

#[test]
#[ignore = "run with scripts/test-live-tunnels.py"]
fn desktop_forwards_allocate_independent_listeners_and_relay_both_directions() {
    let (config, secret, fingerprint) = fixture_context("port");
    let target = TcpListener::bind("127.0.0.1:0").unwrap();
    let open = || {
        let forward =
            reserve_desktop_forward("127.0.0.1".into(), target.local_addr().unwrap().port())
                .unwrap();
        let status = connect_desktop_forward(
            forward.runtime_id.clone(),
            config.clone(),
            secret.clone(),
            fingerprint.clone(),
            None,
        )
        .unwrap();
        assert_eq!(status.state, TunnelState::Running);
        forward
    };
    let first = open();
    let second = open();
    assert_ne!(first.port, second.port);
    assert_ne!(first.runtime_id, second.runtime_id);
    assert!(TcpListener::bind(("127.0.0.1", first.port)).is_err());
    close_live_tunnel_runtime(first.runtime_id).unwrap();
    assert!(TcpStream::connect(("127.0.0.1", first.port)).is_err());
    target.set_nonblocking(true).unwrap();
    let mut client = TcpStream::connect(("127.0.0.1", second.port)).unwrap();
    let timeout = Duration::from_secs(5);
    client.set_read_timeout(Some(timeout)).unwrap();
    let mut server = accept_target(&target);
    let greeting = b"RFB 003.008\n";
    server.write_all(greeting).unwrap();
    let mut received = [0; 12];
    client.read_exact(&mut received).unwrap();
    assert_eq!(&received, greeting);
    server.shutdown(Shutdown::Write).unwrap();
    assert_eq!(
        client.read(&mut received).unwrap(),
        0,
        "server EOF must reach the desktop"
    );
    // The desktop can still write to the server after the inbound EOF.
    client.write_all(greeting).unwrap();
    client.shutdown(Shutdown::Write).unwrap();
    server.read_exact(&mut received).unwrap();
    assert_eq!(&received, greeting);
    assert_eq!(
        server.read(&mut received).unwrap(),
        0,
        "client EOF must reach the server"
    );
    close_live_tunnel_runtime(second.runtime_id).unwrap();
    assert!(TcpStream::connect(("127.0.0.1", second.port)).is_err());
}

#[test]
#[ignore = "run with scripts/test-live-tunnels.py"]
fn desktop_listener_keeps_its_port_through_ssh_loss_and_recovery() {
    let fixture = PathBuf::from(std::env::var("STACIO_TUNNEL_FIXTURE_DIR").unwrap());
    let (config, secret, fingerprint) = fixture_context("interruptible-port");
    let target = TcpListener::bind("127.0.0.1:0").unwrap();
    target.set_nonblocking(true).unwrap();
    let forward =
        reserve_desktop_forward("127.0.0.1".into(), target.local_addr().unwrap().port()).unwrap();
    let address = ("127.0.0.1", forward.port);
    let open_waiting_connection = || {
        let client = TcpStream::connect(address).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        client
    };
    let assert_rejected = |client: &mut TcpStream| match client.read(&mut [0]) {
        Ok(0) => (),
        Err(e) if e.kind() == std::io::ErrorKind::ConnectionReset => (),
        result => panic!("an offline connection should close promptly: {result:?}"),
    };
    let start = || {
        connect_desktop_forward(
            forward.runtime_id.clone(),
            config.clone(),
            secret.clone(),
            fingerprint.clone(),
            None,
        )
    };
    let round_trip = || {
        let mut client = TcpStream::connect(address).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut server = accept_target(&target);
        server.write_all(b"fixture").unwrap();
        let mut reply = [0; 7];
        client.read_exact(&mut reply).unwrap();
        assert_eq!(&reply, b"fixture");
    };
    assert!(matches!(
        acquire_desktop_forward(forward.runtime_id.clone()),
        Err(TunnelError::SshFailed)
    ));
    assert_rejected(&mut open_waiting_connection());
    assert_eq!(start().unwrap().state, TunnelState::Running);
    let lease = acquire_desktop_forward(forward.runtime_id.clone()).unwrap();
    assert_eq!(lease.port(), forward.port);
    round_trip();
    // Hold an SSH direct-tcpip request open without disconnecting the gateway.
    // Another desktop must keep moving, and UI controls must remain responsive.
    let independent_target = TcpListener::bind("127.0.0.1:0").unwrap();
    let independent = reserve_desktop_forward(
        "127.0.0.1".into(),
        independent_target.local_addr().unwrap().port(),
    )
    .unwrap();
    let (stable_config, stable_secret, stable_key) = fixture_context("port");
    connect_desktop_forward(
        independent.runtime_id.clone(),
        stable_config,
        stable_secret,
        stable_key,
        None,
    )
    .unwrap();
    let mut peer = TcpStream::connect(("127.0.0.1", independent.port)).unwrap();
    peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let mut server = accept_target(&independent_target);
    let pause = fixture.join("pause-ssh");
    std::fs::write(&pause, "").unwrap();
    let mut pending_client = open_waiting_connection();
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    while !fixture.join("ssh-paused").exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "forward request did not reach gateway"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    server.write_all(b"x").unwrap();
    let mut byte = [0];
    let received = peer.read_exact(&mut byte);
    let stop_started = std::time::Instant::now();
    close_live_tunnel_runtime(independent.runtime_id).unwrap();
    let stop_elapsed = stop_started.elapsed();
    std::fs::remove_file(&pause).unwrap();
    assert!(
        stop_elapsed < Duration::from_secs(1),
        "stopping an unrelated tunnel took {stop_elapsed:?}"
    );
    received.expect("a slow channel on one gateway stalled an unrelated desktop");
    assert_eq!(byte[0], b'x');
    let mut resumed = accept_target(&target);
    resumed.write_all(b"y").unwrap();
    pending_client.read_exact(&mut byte).unwrap();
    assert_eq!(byte[0], b'y');
    // A request that times out must not close the established channel or
    // deliver a late SSH response to the next desktop on the same gateway.
    std::fs::write(&pause, "").unwrap();
    let mut expired_client = open_waiting_connection();
    expired_client
        .set_read_timeout(Some(Duration::from_secs(12)))
        .unwrap();
    assert_rejected(&mut expired_client);
    std::fs::remove_file(&pause).unwrap();
    let mut late = accept_target(&target);
    assert_rejected(&mut late);
    resumed.write_all(b"z").unwrap();
    pending_client.read_exact(&mut byte).unwrap();
    assert_eq!(byte[0], b'z');
    round_trip();
    drop(resumed);
    drop(pending_client);
    std::fs::write(fixture.join("interrupt-ssh"), "").unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(75);
    loop {
        let status = poll_live_tunnel_runtime(forward.runtime_id.clone()).unwrap();
        if status.message.starts_with("reconnecting") {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "SSH loss not detected: {status:?}"
        );
        std::thread::sleep(Duration::from_millis(30));
    }
    let assert_reserved = || {
        assert_eq!(
            TcpListener::bind(address).unwrap_err().kind(),
            std::io::ErrorKind::AddrInUse
        )
    };
    assert_reserved();
    assert!(!lease.is_ready());
    assert!(matches!(
        acquire_desktop_forward(forward.runtime_id.clone()),
        Err(TunnelError::SshFailed)
    ));
    assert_rejected(&mut open_waiting_connection());
    assert!(start().is_err(), "the gateway is still offline");
    assert_reserved();
    let mut queued_before_restart = open_waiting_connection();
    std::fs::remove_file(fixture.join("interrupt-ssh")).unwrap();
    assert_eq!(start().unwrap().state, TunnelState::Running);
    assert_rejected(&mut queued_before_restart);
    assert!(
        matches!(target.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock),
        "old offline connections must never reach the target through the new SSH worker"
    );
    assert!(lease.is_ready());
    assert_reserved();
    round_trip();
    close_live_tunnel_runtime(forward.runtime_id.clone()).unwrap();
    assert!(!lease.is_ready());
    assert!(matches!(
        acquire_desktop_forward(forward.runtime_id),
        Err(TunnelError::InvalidTransition)
    ));
    assert_reserved();
    assert_rejected(&mut open_waiting_connection());
    drop(lease);
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    loop {
        match TcpListener::bind(address) {
            Ok(_) => break,
            Err(e)
                if e.kind() == std::io::ErrorKind::AddrInUse
                    && std::time::Instant::now() < deadline =>
            {
                std::thread::sleep(Duration::from_millis(15));
            }
            Err(e) => panic!("the original port must be released after the last lease ends: {e}"),
        }
    }
}

fn fixture_context(port_file: &str) -> (SshConnectionConfig, SshAuthSecret, String) {
    let fixture = PathBuf::from(std::env::var("STACIO_TUNNEL_FIXTURE_DIR").unwrap());
    let config = SshConnectionConfig {
        host: "127.0.0.1".into(),
        port: std::fs::read_to_string(fixture.join(port_file))
            .unwrap()
            .trim()
            .parse()
            .unwrap(),
        username: std::env::var("USER").unwrap(),
        auth_method: SshAuthMethod::PrivateKey {
            key_path: fixture.join("client").to_string_lossy().into_owned(),
            passphrase_ref: None,
        },
        connect_timeout_ms: 3000,
    };
    let secret = SshAuthSecret::PrivateKey {
        private_key_pem: std::fs::read_to_string(fixture.join("client")).unwrap(),
        passphrase: None,
    };
    let fingerprint = probe_live_ssh_host_key(config.clone())
        .unwrap()
        .fingerprint_sha256;
    (config, secret, fingerprint)
}

fn assert_remote_request_denied(error: stacio_core::domain::ssh::SshRuntimeError) {
    match error {
        stacio_core::domain::ssh::SshRuntimeError::Transport { message } => {
            assert!(
                message.starts_with("SSH_REMOTE_FORWARD_FAILED:"),
                "{message}"
            );
            assert!(message.contains("Session(-32)"), "{message}");
            assert!(
                message.contains("Unable to complete request for forward-listen"),
                "{message}"
            );
        }
        other => panic!("remote rejection was collapsed to an unrelated error: {other:?}"),
    }
}

#[test]
#[ignore = "run with scripts/test-live-tunnels.py"]
fn live_remote_tunnel_reports_occupied_port_and_can_retry_after_release() {
    let (config, secret, fingerprint) = fixture_context("port");
    let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
    let profile = TunnelProfile {
        id: "loopback_remote_occupied".into(),
        kind: TunnelKind::Remote,
        local_host: "127.0.0.1".into(),
        local_port: 8088,
        remote_host: "127.0.0.1".into(),
        remote_port: occupied.local_addr().unwrap().port(),
    };
    assert_remote_request_denied(
        start_live_local_tunnel_runtime(
            config.clone(),
            secret.clone(),
            fingerprint.clone(),
            profile.clone(),
        )
        .unwrap_err(),
    );
    assert_eq!(
        poll_live_tunnel_runtime(profile.id.clone()).unwrap().state,
        TunnelState::Stopped
    );
    drop(occupied);
    let status =
        start_live_local_tunnel_runtime(config, secret, fingerprint, profile.clone()).unwrap();
    close_live_tunnel_runtime(profile.id).unwrap();
    assert_eq!(status.state, TunnelState::Running);
}

#[test]
#[ignore = "run with scripts/test-live-tunnels.py"]
fn live_remote_tunnel_reports_server_policy_rejection_with_same_error() {
    let (config, secret, fingerprint) = fixture_context("denied-port");
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let profile = TunnelProfile {
        id: "loopback_remote_denied".into(),
        kind: TunnelKind::Remote,
        local_host: "127.0.0.1".into(),
        local_port: 8088,
        remote_host: "127.0.0.1".into(),
        remote_port: reserved.local_addr().unwrap().port(),
    };
    drop(reserved);
    assert_remote_request_denied(
        start_live_local_tunnel_runtime(config, secret, fingerprint, profile.clone()).unwrap_err(),
    );
    assert_eq!(
        poll_live_tunnel_runtime(profile.id).unwrap().state,
        TunnelState::Stopped
    );
}

#!/usr/bin/env python3
"""Exercise the real libssh2 tunnel runtime with disposable loopback sshd servers."""
import argparse
import getpass
import json
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor


def interruptible_gateway(listener, fixture, done):
    upstream = ("127.0.0.1", int((fixture / "port").read_text()))
    interrupted = fixture / "interrupt-ssh"
    paused = fixture / "pause-ssh"
    listener.settimeout(0.1)

    def relay(client):
        with client:
            client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            if interrupted.exists():
                return
            try:
                with socket.create_connection(upstream, timeout=2) as server:
                    client.settimeout(2)
                    while not (done.is_set() or interrupted.exists()):
                        for peer in select.select([client, server], [], [], 0.05)[0]:
                            data = peer.recv(65536)
                            if not data:
                                return
                            if paused.exists():
                                (fixture / "ssh-paused").touch()
                                while paused.exists() and not done.wait(0.01):
                                    pass
                            (server if peer is client else client).sendall(data)
            except OSError:
                pass

    while not done.is_set():
        try:
            client, _ = listener.accept()
        except TimeoutError:
            continue
        threading.Thread(target=relay, args=(client,), daemon=True).start()


def build_desktop_fixture(root, target, fixture):
    # IronRDP Server 0.12 doesn't expose a custom static-channel hook. Register
    # the loopback peers in a private copy, never in the registry or app client.
    source = root / "Tests/fixtures/RDPServer"
    host = next(line.split()[1] for line in subprocess.check_output(["rustc", "-vV"], text=True).splitlines()
                if line.startswith("host:"))
    metadata = json.loads(subprocess.check_output([
        "cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", host,
        "--manifest-path", str(source / "Cargo.toml")], cwd=root))
    package, = (p for p in metadata["packages"] if p["name"] == "ironrdp-server")
    project = fixture / "desktop-test"
    server = project / "server"
    shutil.copytree(source, project, ignore=shutil.ignore_patterns("target"))
    shutil.copytree(Path(package["manifest_path"]).parent, server)
    shutil.copyfile(source / "src/drive_fixture.rs", server / "src/drive_fixture.rs")
    with (server / "src/lib.rs").open("a") as file:
        file.write("\nmod drive_fixture;\n")
    path = server / "src/server.rs"
    attach = "fn attach_channels(&mut self, acceptor: &mut Acceptor) {"
    content = path.read_text()
    if content.count(attach) != 1:
        raise RuntimeError("Update the RDPDR test hook for the locked IronRDP server")
    path.write_text(content.replace(attach, attach + """
        acceptor.attach_static_channel(crate::drive_fixture::Sound);
        acceptor.attach_static_channel(crate::drive_fixture::Drive::default());"""))
    with (project / "Cargo.toml").open("a") as file:
        file.write('\n[patch.crates-io]\nironrdp-server = { path = "server" }\n')
    # Only the copied server's source changes. All dependencies were resolved
    # and fetched by the locked metadata step above.
    subprocess.run(["cargo", "build", "--offline", "--manifest-path", str(project / "Cargo.toml"),
                    "--target-dir", str(target)], cwd=root, check=True)


def desktop_app_round_trip(root, fixture, env, processes):
    subprocess.run(["cargo", "build", "--locked", "--manifest-path", "StacioCore/Cargo.toml"], cwd=root, env=env, check=True)
    subprocess.run(["swift", "build", "--product", "StacioVNCAdapter"], cwd=root, check=True)
    bin_dir = subprocess.check_output(["swift", "build", "--show-bin-path"], cwd=root, text=True).strip()
    adapter = fixture / "Fixture.app/Contents/Adapters/vnc"
    adapter.parent.mkdir(parents=True)
    shutil.copy2(Path(bin_dir) / "StacioVNCAdapter", adapter)

    target = Path(os.environ.get("STACIO_RDP_FIXTURE_BUILD_DIR", root / "StacioCore/target/rdp-fixture"))
    build_desktop_fixture(root, target, fixture)
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
                    "-addext", "basicConstraints=critical,CA:FALSE", "-addext", "extendedKeyUsage=serverAuth",
                    "-keyout", str(fixture / "rdp-key.pem"), "-out", str(fixture / "rdp-cert.pem")],
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True)
    with (fixture / "rdp.log").open("w") as log:
        rdp = subprocess.Popen([str(target.resolve() / "debug/stacio-rdp-fixture"), str(fixture)], stderr=log)
    processes.append(rdp)
    deadline = time.monotonic() + 10
    port_file = fixture / "rdp-port"
    while not (port_file.exists() and port_file.read_text().strip()):
        if rdp.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"Loopback RDP server failed: {(fixture / 'rdp.log').read_text()}")
        time.sleep(0.02)

    def vnc_endpoint(listener):
        listener.settimeout(45)
        with listener.accept()[0] as peer:
            peer.settimeout(10)
            with peer.makefile("rb") as reader:
                peer.sendall(b"RFB 003.008\n")
                assert reader.read(12) == b"RFB 003.008\n"
                peer.sendall(bytes([1, 1]))
                assert reader.read(1) == bytes([1])
                peer.sendall(bytes(4))
                assert reader.read(1) == bytes([1])
                fmt = bytes([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
                peer.sendall(struct.pack(">HH", 16, 16) + fmt + struct.pack(">I", 4) + b"Test")
                peer.sendall(struct.pack(">BBHHHHHi", 0, 0, 1, 0, 0, 16, 16, 0) + bytes([16, 32, 64, 0]) * 256)
                while message := reader.read(1):
                    opcode = message[0]
                    if opcode == 0:
                        reader.read(19)  # SetPixelFormat
                    elif opcode == 2:
                        reader.read(4 * struct.unpack(">xH", reader.read(3))[0])
                    elif opcode == 3:
                        reader.read(9)  # FramebufferUpdateRequest
                    elif opcode == 4:
                        if struct.unpack(">BxxI", reader.read(7)) == (1, 97):
                            (fixture / "vnc-key").touch()
                    elif opcode == 5:
                        if struct.unpack(">BHH", reader.read(5)) == (1, 5, 6):
                            (fixture / "vnc-mouse").touch()
                    elif opcode == 6:
                        length = struct.unpack(">xxxI", reader.read(7))[0]
                        assert length <= 1024 * 1024
                        if reader.read(length) == b"stacio-desktop-fixture":
                            (fixture / "vnc-clipboard").touch()
                    elif opcode == 248:
                        reader.read(reader.read(8)[-1])  # ClientFence
                    else:
                        raise RuntimeError(f"Unexpected VNC client message {opcode}")

    with socket.socket() as vnc, ThreadPoolExecutor(1) as pool:
        vnc.bind(("127.0.0.1", 0))
        vnc.listen(1)
        (fixture / "vnc-port").write_text(str(vnc.getsockname()[1]))
        endpoint = pool.submit(vnc_endpoint, vnc)
        try:
            subprocess.run(["swift", "test", "--filter", "DesktopGatewayLoopbackTests"], cwd=root, env=env, check=True)
            endpoint.result()
        except Exception:
            print((fixture / "rdp.log").read_text(), flush=True)
            raise


def main():
    args = argparse.ArgumentParser()
    args.add_argument("--desktop-app", action="store_true", help="exercise the saved VNC/RDP workbench routes as well")
    options = args.parse_args()
    root = Path(__file__).resolve().parents[1]
    sshd = shutil.which("sshd") or "/usr/sbin/sshd"
    processes = []
    with tempfile.TemporaryDirectory(prefix="stacio-tunnel-fixture-") as directory:
        fixture = Path(directory)
        try:
            for name in ("host", "client"):
                subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(fixture / name)], check=True)
            for name, policy in (("port", "yes"), ("denied-port", "no")):
                with socket.socket() as reserved:
                    reserved.bind(("127.0.0.1", 0))
                    port = reserved.getsockname()[1]
                (fixture / name).write_text(str(port))
                config = fixture / f"{name}.conf"
                config.write_text(f'''Port {port}
ListenAddress 127.0.0.1
HostKey "{fixture / 'host'}"
PidFile "{fixture / (name + '.pid')}"
AuthorizedKeysFile "{fixture / 'client.pub'}"
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
AllowUsers {getpass.getuser()}
AllowTcpForwarding {policy}
LogLevel VERBOSE
''')
                log = open(fixture / f"{name}.log", "w")
                try:
                    process = subprocess.Popen([sshd, "-D", "-e", "-f", str(config)], stderr=log)
                finally:
                    log.close()
                processes.append(process)
                deadline = time.monotonic() + 5
                while True:
                    if process.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError(f"Loopback sshd failed: {(fixture / (name + '.log')).read_text()}")
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                            break
                    except OSError:
                        time.sleep(0.02)
            env = dict(os.environ, STACIO_TUNNEL_FIXTURE_DIR=directory, USER=getpass.getuser())
            with socket.socket() as gateway, ThreadPoolExecutor(1) as pool:
                gateway.bind(("127.0.0.1", 0))
                gateway.listen()
                (fixture / "interruptible-port").write_text(str(gateway.getsockname()[1]))
                done = threading.Event()
                relay = pool.submit(interruptible_gateway, gateway, fixture, done)
                try:
                    subprocess.run([
                        "cargo", "test", "--manifest-path", str(root / "StacioCore/Cargo.toml"),
                        "--test", "live_tunnel_round_trip", "--", "--ignored", "--nocapture",
                    ], env=env, cwd=root, check=True)
                finally:
                    done.set()
                    relay.result()
            if options.desktop_app:
                desktop_app_round_trip(root, fixture, env, processes)
        finally:
            for process in processes:
                process.terminate()
            for process in processes:
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    main()

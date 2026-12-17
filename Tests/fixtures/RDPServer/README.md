# Remote desktop acceptance

Run:

    python3 scripts/test-live-tunnels.py --desktop-app

on a macOS development machine. The script starts disposable loopback OpenSSH, VNC and IronRDP servers. With no tabs open, it starts the SSH forwards from the global tunnel list and checks that the list shows each desktop owner, its gateway and the assigned port. It opens the saved VNC and RDP sessions, checks that they reuse those ports and verifies rendering, mouse, keyboard and clipboard input (including Unicode text for RDP). It drops the RDP connection and checks that Retry reconnects the same pane without prompting for credentials again. Closing each desktop leaves its listener running until it is stopped from the global list. The RDP fixture uses NLA and its own short-lived self-signed certificate. It does not validate Windows-specific behavior or certificate trust-store setup.

The RDP fixture sends a cursor shape without echoing mouse positions. The test checks the visible cursor hotspot, click, drag and right-click input, and a single small screen update in response. It also checks that a window resize does not start a second login or shift clicks before the new frame arrives. Run `STACIO_RDP_EXTENDED=1 python3 scripts/test-live-tunnels.py --desktop-app` for a 3156 × 2004 desktop and 65 seconds of idle time before direct-session input.

The SSH fixture also resets the gateway connection itself and verifies that the desktop listener keeps its original port while the gateway is offline, resumes forwarding on that port after recovery, and releases it on explicit stop. The App test separately covers a saved gateway port change without changing the session ID.

The RDP checks leave certificate verification enabled. The fixture independently hashes the leaf, rejects an unrelated pin, exercises cancellation and explicit trust in the pane, and requires a fresh decision for a new tab. Both direct and forwarded saved sessions must render without asking for the credentials again.

The script adds RDPDR and RDPSND peers to a temporary copy of the pinned server. It checks file reads and writes against two explicitly selected folders, replacement, removal, a refusal, and restoration after changing the display. For Windows acceptance, use the folder button after login, open `\\tsclient\Shared` in Explorer, and repeat the same operations without logging out.

For Windows USB acceptance:

1. Use a Windows RDP server that permits Plug and Play device redirection, with a certificate accepted by macOS. Use a USB device with a unique serial that the Mac does not have claimed by a system driver.
2. After connecting, use USB to select only the intended device. Check that it is recognized without another login and remove it from the same menu. Repeat via an SSH gateway. Verify that Windows can actually use the device and that it is returned to macOS when the session closes. Test both closing the tab and disconnecting the network.
3. Verified connections register a listener for live changes. Only explicitly selected devices may be opened. The app does not expose serial-less devices or USB devices when certificate verification is disabled. For USB storage that macOS already owns, use RDP folder sharing if the task only requires access to files.

For SSHFS acceptance, open a connected direct SSH session and use **View → SSHFS 目录挂载…**. Test both read-only and read-write profiles, remount and unmount, including paths with spaces, and never use a populated directory as a mountpoint.

- **Remote → Mac** requires macFUSE/SSHFS on the Mac and SSH/SFTP on the target. The connection pins the host key from the current Stacio session.
- **Mac → remote** requires Linux with SSHFS on the remote host and macOS Remote Login. Verify key-based login and the Mac host key from the remote account before mounting. The app checks that the mount belongs to its profile before unmounting it.

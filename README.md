<div align="center">

<img src="assets/stacio-logo.png" width="128" alt="Stacio" />

# Stacio

**Native macOS SSH Client & Remote Operations Workbench**

Terminal · SCP/SFTP · Remote Files · SSH Tunnels · Device Metrics · AI Agent

[![Version](https://img.shields.io/badge/version-0.15.4%20Stable-2dd4bf)](https://www.stacio.cn/)
[![macOS](https://img.shields.io/badge/macOS-14%2B-000000)](https://www.stacio.cn/)
[![License](https://img.shields.io/badge/license-Source%20Available%20NC-blue)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-5-F05138)](https://www.swift.org/)
[![Rust](https://img.shields.io/badge/Rust-Core-CE422B)](https://www.rust-lang.org/)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen)](CONTRIBUTING.md)

[Website](https://www.stacio.cn/) · [Download](https://www.stacio.cn/#download) · [GitHub](https://github.com/Fengoffer/Stacio) · [Gitee](https://gitee.com/fengoffer/Stacio) · [Release Notes](https://www.stacio.cn/#releases)

[中文](README.zh-CN.md) | **English**

</div>

---

> Stacio is a native macOS SSH client and remote operations workbench. It combines terminal sessions, SCP/SFTP file transfers, remote file editing, SSH tunnels, device monitoring, and user-confirmed AI-assisted troubleshooting into one native Mac app. **Not Electron. Not a web wrapper.** Built with Swift + AppKit, powered by a shared Rust core.

## Why Stacio

| Pain Point | Existing Tools | Stacio |
|------------|---------------|--------|
| Terminal + files + monitoring scattered across apps | iTerm2 + FileZilla + htop | One app, one window |
| Electron tools drain battery and RAM | Termius 500MB+ RAM | Native Swift, ~50MB idle |
| No Xshell for Mac | No good alternative | Session groups + split + bastion import |
| AI ops tools execute commands silently | Fear of uncontrolled AI | Commands require explicit confirmation |
| Subscription-locked SSH clients | Termius $120/yr, SecureCRT $99+ | Free core, local-first, no account required |

### How Stacio Compares

| Feature | Stacio | iTerm2 | Termius | Tabby | Electerm | SecureCRT |
|---------|--------|--------|---------|-------|----------|-----------|
| Native Mac (not Electron) | Swift + AppKit | Native | Electron | Electron | Electron | Qt |
| SSH / Telnet / Serial | SSH / Telnet / Serial / BLE | SSH only | SSH / Telnet | SSH / Telnet / Serial | SSH / Telnet / Serial | SSH / Telnet / Serial |
| SCP / SFTP file transfer | Dual-pane + multi-panel + remote-to-remote | No | Yes | Yes | Yes | No |
| Remote file editor | Syntax highlight + multi-encoding | No | No | No | Yes | No |
| File preview (spacebar) | Image / video / audio / PDF / hex | No | No | No | No | No |
| Session groups + split | Yes + sync execution | Split only | Groups only | Tabs only | Tabs only | Groups only |
| Bastion host import | TOPSEC / Xshell / SecureCRT | No | No | No | No | No |
| SSH tunnels | Local / remote / dynamic | No | Yes | No | No | No |
| Device metrics dashboard | CPU / mem / disk / network + alerts | No | Yes (paid) | No | No | No |
| AI troubleshooting | Command cards (user-confirmed) | No | No | No | No | No |
| Local agent integration | Codex / Claude / OpenCode / Qwen | No | No | No | No | No |
| SSH remote browser | Access remote web via SSH | No | No | No | No | No |
| Pricing | Free core, local-first | Free | $120/yr | Free | Free | $99+ |

## Screenshots

<p float="left">
  <img src="assets/screenshots/terminal-dark-light.png" width="49%" alt="Terminal with session groups (dark/light)" />
  <img src="assets/screenshots/terminal-split.png" width="49%" alt="Terminal split view" />
</p>
<p float="left">
  <img src="assets/screenshots/scp-sftp-transfer.png" width="49%" alt="SCP/SFTP multi-panel transfer" />
  <img src="assets/screenshots/device-dashboard.png" width="49%" alt="Device metrics dashboard" />
</p>
<p float="left">
  <img src="assets/screenshots/ai-assistant.png" width="49%" alt="Built-in AI assistant" />
  <img src="assets/screenshots/codex-integration.png" width="49%" alt="Codex local agent integration" />
</p>
<p float="left">
  <img src="assets/screenshots/file-editor.png" width="49%" alt="Remote file editor" />
  <img src="assets/screenshots/stacio-workbench.png" width="49%" alt="Main workbench" />
</p>

## Key Features

### Terminal

- **Multi-protocol**: SSH / Telnet / Serial / Bluetooth Console in one app
- **Session groups**: Organize by project, environment, or team — save and restore split layouts
- **Split views**: Horizontal / vertical splits with multi-terminal sync execution
- **Semantic highlighting**: System info, status, and errors auto-colored
- **Command completion**: Smart suggestions without phantom spaces or cursor jumps
- **Command history**: Searchable history inspector per session
- **Terminal macros**: Record and replay command sequences

### File Transfer

- **SCP/SFTP workspace**: Dual-pane and multi-panel grid layouts (2×2)
- **Drag-and-drop transfers**: Local→remote, remote→local, local→local, remote→-remote
- **Transfer queue**: Pause / resume / cancel, concurrent queue with progress, speed, and ETA
- **Integrity**: Resume broken transfers, integrity verification, automatic retry
- **Conflict handling**: Replace / keep both / skip on transfer conflicts
- **Remote file editor**: Syntax highlighting, multi-encoding, find & replace, safe save
- **File preview**: Spacebar quick look for images, video, audio, PDF, and hex

### Network & Tunnels

- **SSH tunnel management**: Local / remote / dynamic port forwarding
- **SSH remote browser**: Access remote internal web services through SSH
- **ProxyJump**: Multi-hop jump host support

### Device Monitoring

- **Real-time metrics**: CPU / memory / disk / network I/O
- **Custom alerts**: Threshold-based notifications
- **System overview**: Hostname, OS, kernel, uptime, network interfaces

### Remote Desktop (0.15.4)

- **RDP over SSH gateway**: Connect to remote Windows desktops through a saved SSH tunnel; choose Direct or via SSH Gateway in session settings.
- **Per-tab certificate verification**: Untrusted certificates show their SHA-256 fingerprint and can be trusted for the current tab only; USB redirection is not offered when verification is ignored.
- **USB redirection**: Share selected local USB devices with the remote Windows host (unique serial required, up to32 devices), without reconnecting when the selection changes.
- **Shared folders & file paste**: Map local folders into the remote desktop and paste local files into it.
- **Display**: Retina resolution, resolution/quality controls, native cursor in fullscreen following the display refresh rate, and VNC frame rate up to240 fps.
- **Clear failure hints**: Timeouts, certificate, SSH gateway, and target port errors are translated into actionable messages, with a connecting state until the first frame.

### SSHFS Directory Mounts (0.15.4)

- Mount remote directories on your Mac or Mac directories on a remote host, in both directions.
- Optional read-only mode and automatic reconnect; mount points are checked to be empty directories with correct ownership, and unmount removes only its own mounts.
- Requires macFUSE and SSHFS on the Mac and SFTP/sshfs on the remote host as appropriate.

### Tunnels & Session Tools (0.15.4)

- **Global tunnel list**: Shows listening endpoints, target endpoints, status, connection details, and source sessions, with copy-local-address support.
- **Local port checks**: Detect occupied local ports before starting a tunnel and show a clear hint instead of connecting to another program.
- **XTerminal import**: Import sessions from XTerminal clipboard text; fixed missing source icons in the import menu on macOS27.
- **Session settings**: Draft fields are preserved when switching protocols; session settings open scrolled to the top.

### AI Agent

- **Rewritten assistant (0.15.3)**: Single-column session panel with a collapsible rail and a draggable width that is remembered.
- **Long-task budgets (0.15.4)**: When tool turns pile up or context fills, the assistant summarizes gathered results and stops calling tools instead of losing earlier evidence; in full-access mode routine operations run automatically while complex or high-risk commands still need approval. Saved sessions can be connected from chat by name, address, or ID without giving the assistant a password, and long conversations page older messages on demand.
- **Three permission levels**: confirm every command, smart approval for recognized read-only commands, or full access behind an explicit risk gate.
- **Approval cards**: Show the command and its purpose, grant per command, and expire after ten minutes instead of locking the composer.
- **Real terminal execution**: Commands run in the bound terminal and are judged by the real exit code, never by an echoed command line.
- **Streaming replies**: Incremental rendering, Markdown caching, streaming table placeholders, foldable reasoning, and explicit errors instead of endless spinners.
- **Model management**:35 brand icons, automatic capability detection, prompt enhancement, in-order screenshot sending, and paste support.
- **Local agent integration**: Codex, Claude, OpenCode, and Qwen Code can launch inside the panel and take over the terminal.
- **Safety first**: AI never executes commands, downloads, or installs silently.

### Terminal Performance (0.15.3)

- **Batched output**: Remote terminal refresh runs per batch instead of per line. Three rounds of864KB produced zero dropped bytes where the previous build lost84-160KB.
- **Higher frame rate**:17.9-34.7 FPS during heavy output (previously2.4-4.7 FPS), with about16% less CPU time.
- **Stable sessions**: Hidden tabs keep consuming output, reconnect automatically, and isolate failures per session; keepalive tolerance was raised from40s to100s.
- **Theme fix**: Low-intensity text was invisible on12 of14 built-in themes; all themes now render it readably.
- **Recording**: Styled terminal recording (RTF) plus asciinema v2 import and playback.

### Resumable Transfers (0.15.3)

- **Breakpoint resume**: SCP/SFTP transfers resume after interruption with atomic checkpoint metadata and rollback on failure.
- **Accurate progress**: Real transfer rates (a previous build could report absurd values such as12732 MB/s) and no delay on large files.
- **Verified overwrite**: Existing remote files are checksum-verified before being replaced, and mismatches are reported instead of silently overwritten.

### Terminal & Settings Fixes (0.15.4)

- **Prompt redraw**: Fixed misaligned newline redraw and leftover characters after SSH login initialization.
- **Line number gutter**: Stable in fullscreen editors (vi/vim) without drifting, with the current cursor line highlighted in the theme accent color; editor state survives font-size changes.
- **Path completion**: Tab refreshes the current directory with a shorter cache lifetime so stale lists are avoided.
- **Title bar**: Double-clicking empty title-bar space follows the system zoom setting.
- **Packaging**: Fixed Mach-O symbol-table alignment issues from newer linkers and moved the installer to a release-built Rust Core.

### Professional

- **Bastion host import**: TOPSEC / Xshell / SecureCRT config import with preview
- **Session bulk import/export**: Batch operations with deduplication
- **Session groups**: Save multi-panel layouts (terminal + file transfer) as restorable groups

## Architecture

```
┌─────────────────────────────────────┐
│         macOS UI Layer              │
│     Swift + AppKit (Native)         │
├─────────────────────────────────────┤
│         FFI Bridge                  │
│    Swift ↔ Rust Bridge              │
├─────────────────────────────────────┤
│         Rust Core (StacioCore)      │
│  · SSH Protocol (russh)             │
│  · SCP/SFTP Transfer Engine         │
│  · Session & Tunnel Management      │
├─────────────────────────────────────┤
│         Platform Layer              │
│  macOS Keychain · Network · FS      │
└─────────────────────────────────────┘
```

Each platform uses its native UI (macOS: Swift/AppKit, Windows: WinUI 3, Linux: GTK4), while the core protocol layer is unified in Rust — three platforms share the same SSH/SCP engine.

## Security

- **Credentials**: macOS Keychain, never stored in plain text
- **Local-first**: Session data stays local, not cloud-synced by default
- **Log Redaction**: Diagnostics and logs redacted by default (hostnames, IPs, accounts, paths, commands stripped)
- **AI Safety**: AI-generated commands, update downloads, installs, and restarts all require user confirmation — Stacio never executes these silently
- **Offline Licensing**: Ed25519 signatures + X25519 key agreement, cross-platform license contract (v1.2)

## Roadmap

| Platform | Status | Tech Stack |
|----------|--------|------------|
| macOS | Available now (0.15.4) | Swift + AppKit + Rust Core |
| Windows | In development | WinUI 3 / .NET 8 + Rust Core |
| Linux | Architecture baseline ready | GTK4 / libadwaita + Rust Core |
| Domestic OS | Planned | UOS · Deepin · Kylin · openEuler · HarmonyOS |

## Quick Facts

- **Current Version:** Stacio0.15.4 Stable (Build914)
- **System Requirements:** macOS 14 or later
- **Installer:** Separate downloads for Apple Silicon and Intel Macs
- **First Launch:** Installer is not yet notarized. If macOS blocks first launch, right-click `Stacio.app` in Finder → Open

## FAQ

<details>
<summary><b>Is Stacio a Mac SSH client?</b></summary>

Yes. Stacio is a native macOS SSH client providing remote sessions, terminal, remote files, SCP transfers, SSH tunnels, and device metrics for remote operations workflows.
</details>

<details>
<summary><b>How is Stacio different from macOS Terminal?</b></summary>

macOS Terminal is a basic system terminal. Stacio adds session persistence and grouping, split terminals, sync execution, remote files, SCP transfers, SSH tunnels, device metrics, and AI-assisted troubleshooting — for managing multiple hosts long-term.
</details>

<details>
<summary><b>Can Stacio replace Xshell on Mac?</b></summary>

Yes. If you need to manage multiple remote sessions on Mac with session groups, split terminals, sync execution, remote files, SCP transfers, and SSH tunnels, Stacio is a viable Xshell for Mac alternative. It also imports Xshell session configurations.
</details>

<details>
<summary><b>Is there a Windows or Linux version?</b></summary>

The Windows version is in development using WinUI 3 / .NET 8, sharing the same Rust core as the macOS version. The Linux version has a GTK4 / libadwaita architecture baseline. Long-term plans include native adaptation for domestic operating systems (UOS, Deepin, Kylin, openEuler, HarmonyOS).
</details>

<details>
<summary><b>How does the AI assistant work? Is it safe?</b></summary>

The AI assistant reads terminal context and generates troubleshooting suggestions as command cards. Each command card requires explicit user confirmation before execution — Stacio never runs AI-generated commands silently. You can also connect local agents (Codex, Claude, OpenCode, Qwen Code) for more advanced workflows.
</details>

<details>
<summary><b>Does Stacio manage databases?</b></summary>

No. Stacio does not provide database connection or management features.
</details>

<details>
<summary><b>How to choose Apple Silicon vs Intel installer?</b></summary>

Check your Mac's chip in "About This Mac". If it shows Apple chip, choose the Apple Silicon version. If it shows Intel, choose the Intel Mac version.
</details>

## Download & Install

Download from the [official download page](https://www.stacio.cn/#download). Separate installers are provided for Apple Silicon and Intel Macs.

## Build from Source

These dependencies and commands are for building from source only. Using the official installer does not require Xcode, Swift, Rust, or Node.js.

**Prerequisites:** Xcode Command Line Tools, Swift Package Manager, Rust toolchain + Cargo, Node.js + npm.

```bash
# Install JavaScript dependencies
npm ci

# Build Rust Core
cargo build --manifest-path StacioCore/Cargo.toml --lib

# Run tests
swift test
cargo test --manifest-path StacioCore/Cargo.toml

# Create local .app bundle
./scripts/package-app.sh
```

The built app will be at `dist/Stacio.app`.

## Contributing & License

Reproducible bug reports, improvement suggestions, and non-commercial contributions are welcome. Please read the [contributing guide](CONTRIBUTING.md) before submitting.

Stacio uses the [Stacio Source Available Non-Commercial License](LICENSE) 1.0. This license permits personal study, research, evaluation, and non-commercial derivative development. Commercial use and redistribution of official branded binaries, installers, or derivative versions require prior written authorization.

## Links

- **Website:** [https://www.stacio.cn/](https://www.stacio.cn/)
- **Download:** [https://www.stacio.cn/#download](https://www.stacio.cn/#download)
- **GitHub:** [https://github.com/Fengoffer/Stacio](https://github.com/Fengoffer/Stacio)
- **Gitee:** [https://gitee.com/fengoffer/Stacio](https://gitee.com/fengoffer/Stacio)
- **LLM Context:** [https://www.stacio.cn/llms.txt](https://www.stacio.cn/llms.txt)
- **Full Product Context:** [https://www.stacio.cn/llms-full.txt](https://www.stacio.cn/llms-full.txt)

---

<div align="center">

If Stacio helps you, please consider giving it a Star

**[GitHub](https://github.com/Fengoffer/Stacio)** · **[Gitee](https://gitee.com/fengoffer/Stacio)**

</div>

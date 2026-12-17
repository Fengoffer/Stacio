<div align="center">

<img src="assets/stacio-logo.png" width="128" alt="Stacio" />

# Stacio

**原生 macOS SSH 客户端与远程运维工作台**

终端 · SCP/SFTP · 远程文件 · SSH 隧道 · 设备看板 · AI Agent

[![版本](https://img.shields.io/badge/版本-0.15.4%20Stable-2dd4bf)](https://www.stacio.cn/)
[![macOS](https://img.shields.io/badge/macOS-14%2B-000000)](https://www.stacio.cn/)
[![许可证](https://img.shields.io/badge/许可证-Source%20Available%20NC-blue)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-5-F05138)](https://www.swift.org/)
[![Rust](https://img.shields.io/badge/Rust-Core-CE422B)](https://www.rust-lang.org/)
[![PR 欢迎贡献](https://img.shields.io/badge/PR-欢迎贡献-brightgreen)](CONTRIBUTING.md)

[官网](https://www.stacio.cn/) · [下载](https://www.stacio.cn/#download) · [GitHub](https://github.com/Fengoffer/Stacio) · [Gitee](https://gitee.com/fengoffer/Stacio) · [更新日志](https://www.stacio.cn/#releases)

**中文** | [English](README.md)

</div>

---

> Stacio 是原生 macOS SSH 客户端与远程运维工作台，在一个桌面应用中管理远程会话、终端、文件传输、隧道、设备状态和经用户确认的 AI 辅助排查。**不是 Electron，不是网页套壳**——Swift + AppKit 原生构建，共享 Rust Core 处理 SSH 协议。

## 为什么选择 Stacio

| 痛点 | 现有方案 | Stacio |
|------|---------|--------|
| 终端 + 文件 + 监控分散在多个应用 | iTerm2 + FileZilla + htop 来回切 | 一个应用全搞定 |
| Electron 工具吃内存、风扇狂转 | Termius 500MB+ 内存 | 原生 Swift，空载约 50MB |
| Xshell 没有 Mac 版 | 找不到替代品 | 会话分组 + 分屏 + 堡垒机导入 |
| AI 运维工具不可控 | 担心 AI 静默执行命令 | 命令需确认后执行，安全可控 |
| SSH 客户端锁定订阅 | Termius $120/年，SecureCRT $99+ | 核心免费，本地优先，无需注册账号 |

### 与同类工具对比

| 能力 | Stacio | iTerm2 | Termius | Tabby | Electerm | SecureCRT |
|------|--------|--------|---------|-------|----------|-----------|
| Mac 原生（非 Electron） | Swift + AppKit | 原生 | Electron | Electron | Electron | Qt |
| SSH / Telnet / 串口 | SSH / Telnet / 串口 / 蓝牙 | 仅 SSH | SSH / Telnet | SSH / Telnet / 串口 | SSH / Telnet / 串口 | SSH / Telnet / 串口 |
| SCP / SFTP 文件传输 | 双栏 + 多面板 + 远端到远端 | 无 | 有 | 有 | 有 | 无 |
| 远程文件编辑器 | 语法高亮 + 多编码 | 无 | 无 | 无 | 有 | 无 |
| 文件快速预览（空格键） | 图片 / 视频 / 音频 / PDF / 十六进制 | 无 | 无 | 无 | 无 | 无 |
| 会话分组 + 分屏 | 有 + 同步执行 | 仅分屏 | 仅分组 | 仅标签页 | 仅标签页 | 仅分组 |
| 堡垒机配置导入 | 天融信 / Xshell / SecureCRT | 无 | 无 | 无 | 无 | 无 |
| SSH 隧道 | 本地 / 远端 / 动态转发 | 无 | 有 | 无 | 无 | 无 |
| 设备指标看板 | CPU / 内存 / 磁盘 / 网络 + 告警 | 无 | 有（付费） | 无 | 无 | 无 |
| AI 辅助排查 | 命令卡片（用户确认后执行） | 无 | 无 | 无 | 无 | 无 |
| 本地 Agent 集成 | Codex / Claude / OpenCode / Qwen | 无 | 无 | 无 | 无 | 无 |
| SSH 远程浏览器 | 通过 SSH 访问远端内网服务 | 无 | 无 | 无 | 无 | 无 |
| 定价 | 核心免费，本地优先 | 免费 | $120/年 | 免费 | 免费 | $99+ |

## 应用截图

<p float="left">
  <img src="assets/screenshots/terminal-dark-light.png" width="49%" alt="深浅色终端界面（含会话分组）" />
  <img src="assets/screenshots/terminal-split.png" width="49%" alt="终端分屏" />
</p>
<p float="left">
  <img src="assets/screenshots/scp-sftp-transfer.png" width="49%" alt="多面板 SCP/SFTP 传输" />
  <img src="assets/screenshots/device-dashboard.png" width="49%" alt="设备看板" />
</p>
<p float="left">
  <img src="assets/screenshots/ai-assistant.png" width="49%" alt="内置 AI 助手" />
  <img src="assets/screenshots/codex-integration.png" width="49%" alt="Codex 本地 Agent 集成" />
</p>
<p float="left">
  <img src="assets/screenshots/file-editor.png" width="49%" alt="远程文件编辑器" />
  <img src="assets/screenshots/stacio-workbench.png" width="49%" alt="主工作台" />
</p>

## 核心能力

### 终端管理

- **多协议**：SSH / Telnet / 串口 / 蓝牙 Console 集于一身
- **会话分组**：按项目、环境或团队组织，支持保存和恢复分屏布局
- **终端分屏**：水平 / 垂直分屏，多终端同步执行
- **语义高亮**：系统信息、状态、错误自动着色
- **命令补全**：智能联想，无幻影空格和光标错位
- **命令历史**：按会话可搜索的命令历史检查器
- **终端宏**：录制和回放命令序列

### 文件传输

- **SCP/SFTP 工作区**：双栏及多面板网格布局（2×2）
- **拖拽传输**：本地→远端、远端→本地、本地→本地、远端→远端
- **传输队列**：暂停 / 恢复 / 取消，并发队列，显示进度、速率和预计剩余时间
- **完整性保障**：断点续传、完整性校验、自动重试
- **冲突处理**：替换 / 保留两者 / 跳过
- **远程文件编辑器**：语法高亮、多编码、查找替换、安全保存
- **文件快速预览**：空格键预览图片、视频、音频、PDF 和十六进制

### 网络与隧道

- **SSH 隧道管理**：本地 / 远端 / 动态端口转发
- **SSH 远程浏览器**：通过 SSH 会话访问远端内网 Web 服务
- **ProxyJump**：多跳跳板机支持

### 设备监控

- **实时指标**：CPU / 内存 / 磁盘 / 网络 I/O
- **自定义告警**：基于阈值的通知
- **系统概览**：主机名、操作系统、内核版本、运行时长、网络接口

###远程桌面（RDP，0.15.4）

- **经 SSH网关连接**：RDP会话可通过已保存的 SSH隧道接入，无需先打开终端；会话设置中可选择「直接连接」或「经 SSH网关」。
- **按标签页验证证书**：首次连接遇到不受信任的证书时展示 SHA-256指纹，可仅对当前标签页选择「信任并连接」；忽略证书验证时不提供 USB重定向。
- **USB重定向**：支持把选定的本地 USB设备共享给远程 Windows（设备需具备唯一序列号，单次连接最多32台），连接期间修改选择无需重新连接。
- **共享目录与文件粘贴**：可选择本地文件夹映射到远程 Windows的共享目录，也可把本地文件粘贴到远程桌面。
- **显示**：支持 Retina分辨率、分辨率与画质调整；全屏时使用原生光标并跟随显示器刷新率；VNC帧率上限提升至240。
- **连接失败提示**：把超时、证书、SSH网关、目标端口等失败原因转换为可操作的中文提示；首次画面到达前显示连接中状态。

### SSHFS目录挂载（0.15.4）

-支持远端 → Mac与 Mac →远端两个方向的 SSHFS目录挂载。
-可设只读、断线后自动恢复；挂载前检查挂载点为空目录与目录所有权，卸载时只移除自己创建的挂载；支持在 Finder中显示与刷新状态。
- Mac上需要安装 macFUSE和 SSHFS，远端需要启用 SFTP并安装 sshfs（按方向要求不同）。

###隧道与会话工具（0.15.4）

- **全局隧道列表**：显示监听端点、目标端点、状态、连接详情与来源会话，并支持复制本地连接地址。
- **端口占用提示**：启动隧道前检查本地端口，被占用时给出明确提示，避免误连到其他程序。
- **XTerminal导入**：支持从 XTerminal的剪贴板文本导入会话；修复 macOS27上导入菜单不显示来源图标的问题。
- **会话设置页**：切换协议时保留已填写草稿；打开时保持顶部内容可见。

### AI辅助

- **助手重写（0.15.3）**：单列会话面板，会话列表可收起，面板宽度可拖动并记住。
- **长任务请求预算（0.15.4）**：工具调用轮次过多或接近上下文上限时，自动汇总已有结果并停止继续调用，保留已取得的证据；完全权限模式下自动执行常规运维命令，复杂或高风险操作仍会请求批准。可在对话中直接连接已保存的会话（说名称、地址或 ID，无需向助手提供密码）；长对话先显示最近消息，可按需加载更早的消息。
- **三档权限**：每条命令确认、智能放行（已识别的只读命令自动执行）、全量放行（有独立风险确认门）。
- **审批卡片**：显示命令与目的，可逐次授权；超过10分钟自动按拒绝处理，不会卡住输入框。
- **真实终端执行**：命令在绑定终端中运行，按真实退出码判断成败，不再把命令回显误判为完成。
- **流式回复**：增量渲染、Markdown缓存、表格流式占位、思考过程可折叠；断流会明确报错而不是一直转圈。
- **模型管理**：35个品牌图标、模型能力自动探测、提示词增强、截图按序发送与粘贴。
- **本地 Agent集成**：Codex / Claude / OpenCode / Qwen Code可在面板内启动并接管终端。
- **安全优先**：AI不会静默执行命令、下载或安装。

###终端性能（0.15.3）

- **批量刷新**：远程终端按批更新而非逐行刷新；三轮864KB负载零丢弃（原实现丢失84–160KB）。
- **更高帧率**：大量输出时17.9–34.7 FPS（原2.4–4.7 FPS），CPU时间下降约16%。
- **连接稳定**：隐藏标签页持续接收输出、断线自动恢复、单会话故障隔离；心跳容错由40秒放宽到100秒。
- **主题修复**：14个内置主题中有12个存在低亮度文字与背景同色不可见的问题，现已全部可读。
- **终端录制**：带样式的 RTF录制，并支持 asciinema v2导入与回放。

###断点续传（0.15.3）

- **断点续传**：SCP/SFTP中断后可恢复，断点元数据原子写入，失败可回滚。
- **真实进度**：速率显示真实（旧版曾出现12732 MB/s这类数值），大文件进度不再延迟。
- **校验后替换**：覆盖远端已存在文件前先校验内容，不一致会明确提示而不是静默覆盖。

### 专业功能

- **堡垒机配置导入**：天融信 / Xshell / SecureCRT 配置导入，支持预览
- **会话批量导入导出**：批量操作，自动去重
- **会话分组**：将多面板布局（终端 + 文件传输）保存为可恢复的分组

## 技术架构

```
┌─────────────────────────────────────┐
│         macOS UI 层                  │
│     Swift + AppKit（原生）           │
├─────────────────────────────────────┤
│         FFI 桥接层                   │
│    Swift ↔ Rust 桥接                │
├─────────────────────────────────────┤
│         Rust Core (StacioCore)      │
│  · SSH 协议 (russh)                  │
│  · SCP/SFTP 传输引擎                 │
│  · 会话管理 · 隧道管理               │
├─────────────────────────────────────┤
│         平台层                       │
│  macOS Keychain · Network · FS      │
└─────────────────────────────────────┘
```

UI 层各平台原生（macOS: Swift/AppKit, Windows: WinUI 3, Linux: GTK4），核心协议层用 Rust 统一——三端共享同一套 SSH/SCP 引擎。

## 安全设计

- **凭据管理**：所有凭据走 macOS Keychain，不存储明文
- **本地优先**：会话数据保存在本地，不默认外传
- **日志脱敏**：诊断和日志默认脱敏（主机名、IP、账号、路径、命令被移除）
- **AI 安全**：AI 生成的命令、更新下载、安装和重启均需用户确认，Stacio 不会静默执行
- **离线许可证**：Ed25519 签名 + X25519 密钥协商，跨平台 License 契约（v1.2）

## 平台路线

| 平台 | 状态 | 技术栈 |
|------|------|--------|
| macOS | 当前可用（0.15.4） | Swift + AppKit + Rust Core |
| Windows | 适配开发中 | WinUI 3 / .NET 8 + Rust Core |
| Linux | 架构基线已定 | GTK4 / libadwaita + Rust Core |
| 国产操作系统 | 规划中 | 统信 UOS · 深度 · 麒麟 · 欧拉 · 鸿蒙 |

## 快速事实

- **当前版本：** Stacio0.15.4 Stable（构建号914）
- **系统要求：** macOS 14 及以上
- **安装包：** 下载页分别提供 Apple Silicon 与 Intel Mac 版本
- **首次打开：** 当前安装包尚未公证。若 macOS 拦截首次启动，请在 Finder 中右键 `Stacio.app`，选择"打开"

## 常见问题

<details>
<summary><b>Stacio 是 Mac SSH 客户端吗？</b></summary>

是。Stacio 是原生 macOS SSH 客户端，提供远程会话、终端、远程文件、SCP 传输、SSH 隧道和设备指标等远程运维工作流。
</details>

<details>
<summary><b>Stacio 与 macOS Terminal 有何不同？</b></summary>

macOS Terminal 是系统自带的终端应用。Stacio 在终端基础上增加会话保存与分组、终端分屏、同步执行、远程文件、SCP 传输、SSH 隧道、设备指标和 AI 辅助排查等能力，便于长期管理多台主机。
</details>

<details>
<summary><b>Stacio 能作为 Xshell for Mac 替代吗？</b></summary>

可以。若你的需求是在 Mac 上管理多个远程会话，并需要会话分组、终端分屏、同步执行、远程文件、SCP 传输和 SSH 隧道，Stacio 可以作为 Xshell for Mac 的替代选择。同时支持导入 Xshell 会话配置。
</details>

<details>
<summary><b>有 Windows 或 Linux 版本吗？</b></summary>

Windows 版正在使用 WinUI 3 / .NET 8 适配开发中，会共享 macOS 版的 Rust Core。Linux 版已有 GTK4 / libadwaita 架构基线。后期还规划国产操作系统（统信 UOS、深度、麒麟、欧拉、鸿蒙）的原生适配。
</details>

<details>
<summary><b>AI 助手是如何工作的？安全吗？</b></summary>

AI 助手读取终端上下文，生成排查建议和命令卡片。每张命令卡片都需要用户明确确认后才会执行——Stacio 不会静默运行 AI 生成的命令。你还可以接入本地 Agent（Codex、Claude、OpenCode、Qwen Code）进行更高级的工作流。
</details>

<details>
<summary><b>Stacio 是否管理数据库？</b></summary>

不管理。Stacio 不提供数据库连接或相关管理功能。
</details>

<details>
<summary><b>如何选择 Apple Silicon 与 Intel 安装包？</b></summary>

在 Mac 的"关于本机"中查看芯片信息。显示 Apple 芯片时选择 Apple Silicon 版本；显示 Intel 时选择 Intel Mac 版本。
</details>

## 下载与安装

请通过 [Stacio 官方下载页](https://www.stacio.cn/#download) 获取当前安装包。下载页分别提供 Apple Silicon 与 Intel Mac 版本。

## 从源码构建

以下依赖和命令仅适用于从源码构建；使用官网安装包不需要安装 Xcode、Swift、Rust 或 Node 开发环境。

**前置条件：** Xcode Command Line Tools、Swift Package Manager、Rust toolchain + Cargo、Node.js + npm。

```bash
# 安装 JavaScript 依赖
npm ci

# 构建 Rust Core
cargo build --manifest-path StacioCore/Cargo.toml --lib

# 运行测试
swift test
cargo test --manifest-path StacioCore/Cargo.toml

# 创建本地 .app
./scripts/package-app.sh
```

打包完成后应用位于 `dist/Stacio.app`。

## 贡献与许可证

欢迎围绕可复现的问题、改进建议和非商业贡献参与项目；提交前请先阅读[贡献指南](CONTRIBUTING.md)。

Stacio 使用 [Stacio Source Available Non-Commercial License](LICENSE) 1.0。该许可证允许个人学习、研究、评估和非商业二次开发；商业使用以及官方品牌二进制、安装包或衍生版本的再分发，均需要事先获得书面授权。

## 链接

- **官网：** [https://www.stacio.cn/](https://www.stacio.cn/)
- **下载：** [https://www.stacio.cn/#download](https://www.stacio.cn/#download)
- **GitHub：** [https://github.com/Fengoffer/Stacio](https://github.com/Fengoffer/Stacio)
- **Gitee：** [https://gitee.com/fengoffer/Stacio](https://gitee.com/fengoffer/Stacio)
- **LLM Context：** [https://www.stacio.cn/llms.txt](https://www.stacio.cn/llms.txt)
- **Full Product Context：** [https://www.stacio.cn/llms-full.txt](https://www.stacio.cn/llms-full.txt)

---

<div align="center">

如果 Stacio 对你有帮助，欢迎给个 Star

**[GitHub](https://github.com/Fengoffer/Stacio)** · **[Gitee](https://gitee.com/fengoffer/Stacio)**

</div>

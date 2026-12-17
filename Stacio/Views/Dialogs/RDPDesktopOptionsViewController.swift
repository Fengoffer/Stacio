import AppKit
import StacioCoreBindings

enum RDPDesktopTool: Int, CaseIterable {
    case display, folder, usb
    var identifier: String { switch self { case .display: "display"; case .folder: "folder"; case .usb: "usb" } }
    var label: String { switch self { case .display: "显示"; case .folder: "共享目录"; case .usb: "USB" } }
    var title: String { switch self { case .display: "显示设置"; case .folder: "共享目录"; case .usb: "USB 重定向" } }
    var symbol: String { switch self { case .display: "display"; case .folder: "folder"; case .usb: "cable.connector" } }
}

/// Only the section opened from the RDP tab is editable. Credentials and the
/// other two sections stay with this connection, never in the saved settings.
@MainActor
final class RDPDesktopOptionsViewController: NSViewController {
    static func confirmation(for tool: RDPDesktopTool, options: RDPSessionFormResult) -> String {
        switch tool {
        case .folder:
            guard let name = options.drive?.split(separator: ":", maxSplits: 1).first else { return "已停止共享目录。" }
            return "已共享，可在 Windows 资源管理器打开 \\\\tsclient\\\(name)"
        case .usb:
            return options.usbDevices.isEmpty ? "已停止 USB 重定向。" : "已连接 \(options.usbDevices.count) 台 USB 设备。"
        case .display: return ""
        }
    }

    static func message(for error: Error) -> String {
        switch error as? RdpRedirectError {
        case .DriveUnavailable: return "远程桌面未开放驱动器通道，请确认已登录并允许驱动器重定向。"
        case .DriveRejected: return "Windows 拒绝了共享目录，请检查驱动器重定向策略或共享名称。"
        case .LocalAccess: return "Mac 无法访问此目录，请检查访问权限或重新选择。"
        case .UsbUnavailable: return "远程桌面未开放 USB 重定向。存储设备可以使用「共享目录」。"
        case .UsbBusy: return "Mac 无法占用这台 USB 设备，请关闭使用它的应用后重试。"
        case .UsbMissing: return "无法唯一识别所选 USB 设备，请检查连接后重新选择。"
        case .UsbClosed: return "USB 连接已关闭，请检查设备和 Windows 的 USB 重定向设置。"
        case .Certificate: return RDPUSBRedirectCapabilityView.certificateMessage
        case .Pending: return "正在等待 Windows 确认。"
        case .Timeout: return "Windows 未及时确认，请检查重定向策略后重试。"
        case .Disconnected: return "远程桌面已断开。"
        case .none: return "无法访问共享目录，请检查权限或重新选择。"
        }
    }

    private let tool: RDPDesktopTool
    private let failure: String?
    private let original: RDPSessionFormResult
    private let display = RDPDisplayControls(prefix: "Stacio.RDP.live")
    private let path = NSTextField(labelWithString: "")
    private let clear = NSButton(title: "移除", target: nil, action: nil)
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let apply = NSButton(title: "应用", target: nil, action: nil)
    private var usb: RDPUSBRedirectCapabilityView?
    private var drive: String?
    private var selectedDrive: ValidatedRDPDrive?
    private var submitted: RDPSessionFormResult?

    init(tool: RDPDesktopTool, original: RDPSessionFormResult, windowPixels: CGSize?, failure: String? = nil) {
        self.failure = failure
        display.automaticSize = windowPixels
        self.tool = tool
        self.original = original
        self.drive = original.drive
        self.selectedDrive = original.selectedDrive
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func present(on window: NSWindow, onApply: @escaping (RDPSessionFormResult) -> Void) {
        let sheet = NSWindow(contentViewController: self)
        sheet.styleMask = [.titled]
        sheet.isReleasedWhenClosed = false
        sheet.setContentSize(view.fittingSize)
        window.beginSheet(sheet) { [self] response in
            if response == .OK, let submitted { onApply(submitted) }
        }
    }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        let title = NSTextField(labelWithString: tool.title)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        stack.addArrangedSubview(title)
        func row(_ control: NSView) {
            stack.addArrangedSubview(control)
            control.widthAnchor.constraint(equalToConstant: 396).isActive = true
        }
        switch tool {
        case .display:
            if let value = RDPDisplaySettings(width: original.width, height: original.height,
                                              quality: original.quality, fitsWindow: original.fitsWindow) {
                display.apply(value)
            }
            display.onChange = { [weak self] in self?.refresh() }
            display.quality.target = self
            display.quality.action = #selector(refresh)
            row(RDPFormLayout.row("分辨率", display.resolution))
            row(RDPFormLayout.row("画质", display.quality))
        case .folder:
            let choose = NSButton(title: "选择…", target: self, action: #selector(chooseFolder))
            clear.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.live.remove")
            path.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.live.path")
            clear.target = self
            clear.action = #selector(removeFolder)
            path.lineBreakMode = .byTruncatingMiddle
            path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            path.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let controls = NSStackView(views: [path, NSView(), clear, choose])
            controls.spacing = 8
            row(controls)
        case .usb:
            let devices = IOKitRDPUSBDeviceEnumerator().enumerateDevices()
            let list = RDPUSBRedirectCapabilityView(devices: devices, selected: original.usbDevices, showsHeading: false)
            list.requireVerifiedCertificate(!original.ignoreCert)
            list.onChange = { [weak self] in self?.refresh() }
            usb = list
            if devices.count < 6 {
                row(list)
                break
            }
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            scroll.documentView = list
            row(scroll)
            list.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                scroll.heightAnchor.constraint(equalToConstant: min(320, 114 + CGFloat(devices.count) * 30))
            ])
        }
        notice.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.live.notice")
        notice.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        notice.textColor = .secondaryLabelColor
        row(notice)
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelOperation(_:)))
        cancel.keyEquivalent = "\u{1b}"
        apply.target = self
        apply.action = #selector(confirm)
        apply.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.live.apply")
        for button in [cancel, apply] {
            StacioDesignSystem.styleSheetButton(button, isDefault: button === apply)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        }
        let actions = NSStackView(views: [NSView(), cancel, apply])
        actions.spacing = 10
        row(actions)
        view = stack
        refresh()
    }

    private var candidate: RDPSessionFormResult? {
        if tool == .display && display.settings == nil { return nil }
        let settings = tool == .display ? display.settings : nil
        var next = RDPSessionFormResult(
            user: original.user, password: original.password, domain: original.domain,
            security: original.security, ignoreCert: original.ignoreCert,
            width: settings?.width ?? original.width, height: settings?.height ?? original.height,
            quality: settings?.quality ?? original.quality, fitsWindow: settings?.fitsWindow ?? original.fitsWindow,
            usbDevices: usb?.selectedDevices ?? original.usbDevices
        )
        next.drive = drive
        next.selectedDrive = selectedDrive
        return next
    }

    @objc private func refresh() {
        let next = candidate
        let retry = failure != nil && (tool == .folder ? drive != nil : tool == .usb && !original.usbDevices.isEmpty)
        apply.isEnabled = next != nil && (next != original || retry)
        notice.textColor = next == nil ? .systemRed : .secondaryLabelColor
        switch tool {
        case .display:
            apply.title = "应用并重连"
            notice.stringValue = next == nil ? RDPFormLayout.sizeHint : "适应窗口会按显示器的实际像素调整分辨率。更改将保存到此会话。"
        case .folder:
            let directory = drive?.split(separator: ":", maxSplits: 1).last.map(String.init)
            path.stringValue = directory ?? "未共享目录"
            path.toolTip = directory
            clear.isEnabled = directory != nil
            apply.title = drive == nil && original.drive != nil ? "停止共享" : original.drive == nil ? "共享" : "更新共享"
            if next == original, drive != nil, failure == nil {
                notice.stringValue = Self.confirmation(for: .folder, options: original)
            } else {
                notice.stringValue = "所选目录仅在此标签页共享。Windows 可以读写其中的文件。"
            }
        case .usb:
            notice.stringValue = "更改立即应用到当前远程桌面。关闭此标签页后停止重定向。"
        }
        if let failure, next == original {
            notice.stringValue = failure
            notice.textColor = .systemOrange
        }
    }

    @objc private func chooseFolder() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.selectFolder(url)
        }
    }

    func selectFolder(_ url: URL) {
        let name = original.drive?.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "Shared"
        drive = "\(name):\(url.path)"
        selectedDrive = try? EmbeddedRDPGraphicsSession.validateDrive(drive)
        refresh()
    }

    @objc private func removeFolder() { drive = nil; selectedDrive = nil; refresh() }

    @objc private func confirm() {
        guard apply.isEnabled, let next = candidate, let sheet = view.window else { return }
        do {
            if tool == .folder, next.drive != nil {
                guard let selectedDrive else { throw RdpRedirectError.LocalAccess }
                _ = try EmbeddedRDPGraphicsSession.validateDrive(next.drive, matching: selectedDrive)
            }
        } catch {
            notice.stringValue = "无法访问共享目录，请重新选择或移除目录。"
            notice.textColor = .systemRed
            return
        }
        submitted = next
        sheet.sheetParent?.endSheet(sheet, returnCode: .OK)
    }

    override func cancelOperation(_ sender: Any?) {
        if let sheet = view.window { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }
}

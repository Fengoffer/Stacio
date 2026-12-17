import AppKit
import StacioCoreBindings

// Only display preferences are persisted. Folder and USB access belong to a single connection.
struct RDPDisplaySettings: Equatable {
    static let dimensions = 1...EmbeddedRDPGraphicsSession.maximumDesktopDimension
    static let qualities = 1...10
    var width = 1280
    var height = 800
    var quality = 7
    var fitsWindow = true

    static func fittedSize(_ points: CGSize, scale: CGFloat) -> CGSize? {
        guard points.width.isFinite, points.height.isFinite, scale.isFinite, scale >= 1,
              points.width >= 200, points.height >= 200 else { return nil }
        let factor = min(scale, CGFloat(dimensions.upperBound) / max(points.width, points.height))
        return CGSize(width: max(200, floor(points.width * factor / 2) * 2),
                      height: max(200, floor(points.height * factor / 2) * 2))
    }

    init() {}

    init?(width: Int, height: Int, quality: Int, fitsWindow: Bool = false) {
        guard Self.dimensions.contains(width), Self.dimensions.contains(height),
              Self.qualities.contains(quality) else {
            return nil
        }
        self.width = width
        self.height = height
        self.quality = quality
        self.fitsWindow = fitsWindow
    }

    init(config: [String: Any]) {
        if let width = config["rdpWidth"] as? Int, let height = config["rdpHeight"] as? Int,
           Self.dimensions.contains(width), Self.dimensions.contains(height) {
            self.width = width
            self.height = height
        }
        // Older versions persisted the default even when no size was chosen.
        fitsWindow = config["rdpFitsWindow"] as? Bool ?? (width == 1280 && height == 800)
        if let quality = config["rdpQuality"] as? Int, Self.qualities.contains(quality) {
            self.quality = quality
        }
    }

    func write(to config: inout [String: Any]) {
        config["rdpWidth"] = width
        config["rdpHeight"] = height
        config["rdpQuality"] = quality
        config["rdpFitsWindow"] = fitsWindow
    }

    func updatingConfigJSON(_ existingJSON: String?) -> String? {
        var config: [String: Any] = [:]
        if let existingJSON {
            guard let data = existingJSON.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            config = object
        }
        write(to: &config)
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

public struct RDPSessionFormPrefill: Equatable, CustomDebugStringConvertible {
    var password: String = ""
    var display = RDPDisplaySettings()
    var destination = ""
    var showsOptions = false
    public var debugDescription: String { "RDPSessionFormPrefill(security: \(security))" }
    public let user: String
    public let domain: String?
    public let security: RDPSecurityType
    public let ignoreCert: Bool

    public init(
        user: String = "",
        domain: String? = nil,
        security: RDPSecurityType = .nla,
        ignoreCert: Bool = false
    ) {
        self.user = user
        let trimmedDomain = domain?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.domain = trimmedDomain?.isEmpty == false ? trimmedDomain : nil
        self.security = RDPSecurityType.supportedConnectionTypes.contains(security) ? security : .nla
        self.ignoreCert = ignoreCert
    }

    public init(user: String, configJSON: String?) {
        guard let configJSON,
              let data = configJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            self.init(user: user)
            return
        }

        let domain = object["rdpDomain"] as? String
        let rawSecurity = (object["rdpSecurity"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let decodedSecurity = rawSecurity.flatMap(RDPSecurityType.init(rawValue:)) ?? .nla
        self.init(
            user: user,
            domain: domain,
            security: decodedSecurity,
            ignoreCert: object["rdpIgnoreCert"] as? Bool ?? false
        )
        display = RDPDisplaySettings(config: object)
    }

    var directConnection: RDPSessionFormResult? {
        let username = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !showsOptions, !username.isEmpty, !password.isEmpty else { return nil }
        return RDPSessionFormResult(
            user: username, password: password, domain: domain, security: security, ignoreCert: ignoreCert,
            width: display.width, height: display.height, quality: display.quality, fitsWindow: display.fitsWindow
        )
    }
}

public struct RDPSessionFormResult: Equatable, CustomDebugStringConvertible {
    public var debugDescription: String { "RDPSessionFormResult(security: \(security), size: \(width)x\(height))" }
    public let user: String
    public let password: String
    public let domain: String?
    public let security: RDPSecurityType
    public let ignoreCert: Bool
    public let width: Int
    public let height: Int
    public let quality: Int
    public let fitsWindow: Bool
    public internal(set) var drive: String?
    // In-memory only. Carry the user's directory identity across display
    // changes and retries, never into a saved session or command line.
    var selectedDrive: ValidatedRDPDrive?
    public internal(set) var usbDevices: [RdpUsbSelection]

    public init(
        user: String,
        password: String,
        domain: String?,
        security: RDPSecurityType,
        ignoreCert: Bool,
        width: Int,
        height: Int,
        quality: Int,
        fitsWindow: Bool = false,
        drive: String? = nil,
        usbDevices: [RdpUsbSelection] = []
    ) {
        self.user = user
        self.password = password
        self.domain = domain
        self.security = security
        self.ignoreCert = ignoreCert
        self.width = width
        self.height = height
        self.quality = quality
        self.fitsWindow = fitsWindow
        self.drive = drive
        self.selectedDrive = try? EmbeddedRDPGraphicsSession.validateDrive(drive)
        self.usbDevices = usbDevices
    }

    /// 转换为 EmbeddedRDPSessionOptions，需要外部提供 host 和 port。
    public func makeOptions(host: String, port: UInt16) -> EmbeddedRDPSessionOptions {
        var options = EmbeddedRDPSessionOptions(
            host: host,
            port: port,
            user: user,
            password: password,
            domain: domain,
            width: width,
            height: height,
            quality: quality,
            fitsWindow: fitsWindow,
            ignoreCert: ignoreCert,
            security: security,
            drive: drive,
            usbDevices: usbDevices
        )
        options.selectedDrive = selectedDrive
        return options
    }

    /// 转换为 GraphicsRuntimeStartRequest 的 arguments 数组。
    public func makeAdapterArguments(desktopSize: CGSize? = nil) -> [String] {
        var args: [String] = [
            "--user", user,
            "--password", password,
            "--width", String(desktopSize.map { Int($0.width) } ?? width),
            "--height", String(desktopSize.map { Int($0.height) } ?? height),
            "--quality", String(quality),
            "--security", security.rawValue
        ]
        if let domain, !domain.isEmpty {
            args.append(contentsOf: ["--domain", domain])
        }
        if ignoreCert {
            args.append("--ignore-cert")
        }
        if let drive, !drive.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--drive", drive])
        }
        return args
    }
}

public final class RDPSessionFormViewController: NSViewController, NSTextFieldDelegate {
    private static let supportedSecurityTypes = RDPSecurityType.supportedConnectionTypes
    private let completionHandler: (RDPSessionFormResult?) -> Void
    private let prefill: RDPSessionFormPrefill
    private let usbDeviceEnumerator: any RDPUSBDeviceEnumerating
    private var usbCapabilityView: RDPUSBRedirectCapabilityView?

    private let userField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let domainField = NSTextField()
    private let securityPopup = NSPopUpButton()
    private let ignoreCertSwitch = NSSwitch()
    private let displayControls = RDPDisplayControls(prefix: "Stacio.RDP")
    private let driveNameField = NSTextField()
    private let drivePathField = NSTextField()
    private var pickedFolder: (path: String, drive: ValidatedRDPDrive?)?
    private let chooseDrivePathButton = NSButton(title: "选择…", target: nil, action: nil)
    private let connectButton = NSButton(title: "连接", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)

    /// 只预填用户名的兼容入口。
    public convenience init(
        prefillUser: String = "",
        completionHandler: @escaping (RDPSessionFormResult?) -> Void
    ) {
        self.init(
            prefill: RDPSessionFormPrefill(user: prefillUser),
            usbDeviceEnumerator: IOKitRDPUSBDeviceEnumerator(),
            completionHandler: completionHandler
        )
    }

    public convenience init(
        prefill: RDPSessionFormPrefill,
        completionHandler: @escaping (RDPSessionFormResult?) -> Void
    ) {
        self.init(
            prefill: prefill,
            usbDeviceEnumerator: IOKitRDPUSBDeviceEnumerator(),
            completionHandler: completionHandler
        )
    }

    init(
        prefill: RDPSessionFormPrefill,
        usbDeviceEnumerator: any RDPUSBDeviceEnumerating,
        completionHandler: @escaping (RDPSessionFormResult?) -> Void
    ) {
        self.prefill = prefill
        self.usbDeviceEnumerator = usbDeviceEnumerator
        self.completionHandler = completionHandler
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static let compactSize = NSSize(width: 464, height: 228)
    private let optionsButton = NSButton(title: "显示选项", target: nil, action: nil)
    private let optionsScroll = NSScrollView()
    private let validationHint = NSTextField(labelWithString: "")
    private let optionsStack = NSStackView()
    private var expanded = false
    private var hasPrefilledPassword = false

    private var initialField: NSTextField {
        prefill.user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? userField : passwordField
    }

    public override func loadView() {
        let container = StacioAppearanceRefreshView(frame: NSRect(origin: .zero, size: Self.compactSize))
        StacioDesignSystem.setLayerBackgroundColor(container, color: .windowBackgroundColor)
        view = container
        configureControls()

        let title = NSTextField(labelWithString: "RDP 远程桌面")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let destination = NSTextField(labelWithString: prefill.destination)
        destination.lineBreakMode = .byTruncatingMiddle
        destination.toolTip = prefill.destination
        destination.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        destination.textColor = .secondaryLabelColor
        destination.isHidden = prefill.destination.isEmpty
        destination.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [title, destination])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 3
        let userRow = RDPFormLayout.row("用户名", userField)
        let passwordRow = RDPFormLayout.row("密码", passwordField)
        let separator = NSBox()
        separator.boxType = .separator
        let footer = NSStackView(views: [optionsButton, NSView(), cancelButton, connectButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        validationHint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        validationHint.textColor = .systemRed
        validationHint.alignment = .right
        validationHint.lineBreakMode = .byTruncatingTail
        validationHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for child in [header, userRow, passwordRow, optionsScroll, validationHint, separator, footer] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
            // Leave room inside the clip view for the native focus ring.
            let inset: CGFloat = child === separator ? 0 : (child === optionsScroll ? 14 : 20)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
                child.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset)
            ])
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            header.heightAnchor.constraint(lessThanOrEqualToConstant: 42),
            destination.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor),
            userRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 70),
            userRow.heightAnchor.constraint(equalToConstant: 32),
            passwordRow.topAnchor.constraint(equalTo: userRow.bottomAnchor, constant: 10),
            passwordRow.heightAnchor.constraint(equalToConstant: 32),
            optionsScroll.topAnchor.constraint(equalTo: passwordRow.bottomAnchor, constant: 6),
            optionsScroll.bottomAnchor.constraint(equalTo: validationHint.topAnchor, constant: -2),
            validationHint.bottomAnchor.constraint(equalTo: separator.topAnchor, constant: -4),
            separator.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            cancelButton.widthAnchor.constraint(equalToConstant: 86),
            connectButton.widthAnchor.constraint(equalToConstant: 86)
        ])
        configureOptions()
        setExpanded(prefill.showsOptions)
        validateAndUpdateConnectButton()
    }

    private func configureControls() {
        for (field, key, label) in [(userField, "user", "用户名"), (passwordField, "password", "密码"),
                                   (domainField, "domain", "域"), (driveNameField, "driveName", "共享名称"),
                                   (drivePathField, "drivePath", "共享目录")] {
            StacioDesignSystem.styleTextField(field)
            field.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.\(key)")
            field.setAccessibilityLabel(label)
            field.delegate = self
            field.target = self
            field.action = #selector(validateAndUpdateConnectButton)
        }
        userField.placeholderString = "请输入用户名"
        passwordField.placeholderString = "请输入密码"
        domainField.placeholderString = "可选，如 CORP"
        driveNameField.placeholderString = "可选，如 Shared"
        drivePathField.placeholderString = "选择本地文件夹"
        userField.stringValue = prefill.user
        passwordField.stringValue = prefill.password
        hasPrefilledPassword = !prefill.password.isEmpty
        domainField.stringValue = prefill.domain ?? ""
        StacioDesignSystem.stylePopupButton(securityPopup)
        securityPopup.addItems(withTitles: Self.supportedSecurityTypes.map(\.displayName))
        securityPopup.selectItem(at: Self.supportedSecurityTypes.firstIndex(of: prefill.security) ?? 0)
        securityPopup.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.security")
        securityPopup.setAccessibilityLabel("安全类型")
        ignoreCertSwitch.target = self
        ignoreCertSwitch.action = #selector(ignoreCertToggled)
        ignoreCertSwitch.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.ignoreCert")
        ignoreCertSwitch.setAccessibilityLabel("忽略证书验证")
        ignoreCertSwitch.state = prefill.ignoreCert ? .on : .off
        displayControls.apply(prefill.display)
        displayControls.onChange = { [weak self] in self?.validateAndUpdateConnectButton() }
        for (button, action, key) in [(optionsButton, #selector(toggleOptions), "options"),
                                      (chooseDrivePathButton, #selector(chooseDrivePath), "chooseDrive"),
                                      (cancelButton, #selector(cancelPressed), "cancel"),
                                      (connectButton, #selector(connectPressed), "connect")] {
            button.target = self
            button.action = action
            button.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.\(key)")
            StacioDesignSystem.styleSheetButton(button, isDefault: button === connectButton)
        }
        cancelButton.keyEquivalent = "\u{1b}"
    }

    private func configureOptions() {
        optionsScroll.drawsBackground = false
        optionsScroll.borderType = .noBorder
        optionsScroll.hasVerticalScroller = true
        optionsScroll.autohidesScrollers = true
        optionsScroll.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.optionsScroll")
        let document = OptionsDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        optionsScroll.documentView = document
        optionsStack.orientation = .vertical
        optionsStack.alignment = .leading
        optionsStack.spacing = 10
        optionsStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(optionsStack)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: optionsScroll.contentView.widthAnchor),
            optionsStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 6),
            optionsStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -6),
            optionsStack.topAnchor.constraint(equalTo: document.topAnchor, constant: 6),
            optionsStack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8)
        ])
        let drivePathRow = NSStackView(views: [drivePathField, chooseDrivePathButton])
        drivePathRow.alignment = .centerY
        drivePathRow.spacing = 8
        drivePathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chooseDrivePathButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let divider = NSBox()
        divider.boxType = .separator
        let sharing = NSTextField(labelWithString: "本次连接共享")
        sharing.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        [RDPFormLayout.row("域", domainField),
         RDPFormLayout.row("安全类型", securityPopup),
         RDPFormLayout.row("忽略证书", ignoreCertSwitch, fill: false),
         RDPFormLayout.row("分辨率", displayControls.resolution),
         RDPFormLayout.row("画质", displayControls.quality),
         divider, sharing,
         RDPFormLayout.row("共享目录", drivePathRow),
         RDPFormLayout.row("共享名称", driveNameField)].forEach(addOption)
    }

    private func addOption(_ option: NSView) {
        optionsStack.addArrangedSubview(option)
        option.widthAnchor.constraint(equalTo: optionsStack.widthAnchor).isActive = true
    }

    private final class OptionsDocument: NSView {
        override var isFlipped: Bool { true }
    }

    private func setExpanded(_ value: Bool) {
        expanded = value
        if expanded, usbCapabilityView == nil {
            let usb = RDPUSBRedirectCapabilityView(devices: usbDeviceEnumerator.enumerateDevices())
            usb.requireVerifiedCertificate(ignoreCertSwitch.state != .on)
            usbCapabilityView = usb
            addOption(usb)
        }
        optionsScroll.isHidden = !expanded
        optionsButton.title = expanded ? "隐藏选项" : "显示选项"
    }

    private func contentSize(for parent: NSWindow?) -> NSSize {
        guard expanded else { return Self.compactSize }
        let available = parent?.contentLayoutRect.height ?? 680
        return NSSize(width: Self.compactSize.width, height: min(678, max(400, available - 24)))
    }

    @objc private func toggleOptions() {
        if expanded, let window = view.window,
           let editor = window.firstResponder as? NSTextView, let field = editor.delegate as? NSView,
           field.isDescendant(of: optionsScroll) {
            window.makeFirstResponder(initialField)
        }
        setExpanded(!expanded)
        validateAndUpdateConnectButton()
        if let window = view.window {
            window.setContentSize(contentSize(for: window.sheetParent))
        }
        view.layoutSubtreeIfNeeded()
        optionsScroll.documentView?.scroll(.zero)
    }

    @objc private func validateAndUpdateConnectButton() {
        let user = userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasPrefilledPassword {
            let originalUser = prefill.user.trimmingCharacters(in: .whitespacesAndNewlines)
            let domain = domainField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if (!originalUser.isEmpty && user != originalUser) || domain != (prefill.domain ?? "") {
                passwordField.stringValue = ""
                hasPrefilledPassword = false
            }
        }
        let driveName = driveNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let drivePath = drivePathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let error: String?
        if displayControls.settings == nil {
            error = RDPFormLayout.sizeHint
        } else if driveName.isEmpty != drivePath.isEmpty {
            error = "请同时填写共享目录和共享名称。"
        } else if !driveName.isEmpty && !EmbeddedRDPGraphicsSession.isValidDriveName(driveName) {
            error = "共享名称限 32 个字符，可用英文字母、数字、空格及 . _ -。"
        } else {
            error = nil
        }
        let sharing = !expanded && (!drivePath.isEmpty || usbCapabilityView?.selectedDevices.isEmpty == false)
        validationHint.stringValue = error ?? (sharing ? "本次连接将共享所选文件夹或 USB 设备。" : "")
        validationHint.textColor = error == nil ? .secondaryLabelColor : .systemRed
        connectButton.isEnabled = !user.isEmpty && !passwordField.stringValue.isEmpty && error == nil
    }

    // MARK: - 动作

    public func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === passwordField { hasPrefilledPassword = false }
        validateAndUpdateConnectButton()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if control === userField && passwordField.stringValue.isEmpty {
                view.window?.makeFirstResponder(passwordField)
            } else {
                connectPressed()
            }
        case #selector(NSResponder.cancelOperation(_:)):
            cancelPressed()
        default:
            return false
        }
        return true
    }

    @objc private func ignoreCertToggled() {
        usbCapabilityView?.requireVerifiedCertificate(ignoreCertSwitch.state != .on)
    }

    @objc private func chooseDrivePath() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let directory = panel.url else { return }
            self?.selectDriveFolder(directory)
        }
    }

    func selectDriveFolder(_ directory: URL) {
        drivePathField.stringValue = directory.path
        // The user can edit the Windows share name while this sheet is open.
        // Pin the local directory now, independently of that display name.
        pickedFolder = (directory.path, try? EmbeddedRDPGraphicsSession.validateDrive("Shared:\(directory.path)"))
        if driveNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            driveNameField.stringValue = "Shared"
        }
        validateAndUpdateConnectButton()
    }

    @objc private func connectPressed() {
        validateAndUpdateConnectButton()
        guard connectButton.isEnabled else { return }
        let user = userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = passwordField.stringValue

        let domain = domainField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let securityIndex = securityPopup.indexOfSelectedItem
        guard Self.supportedSecurityTypes.indices.contains(securityIndex) else { return }
        let security = Self.supportedSecurityTypes[securityIndex]
        guard let display = displayControls.settings else { return }
        let driveName = driveNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // A space at the end of a selected folder name is significant on macOS.
        let path = drivePathField.stringValue
        let rawDrivePath = path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : path
        guard driveName.isEmpty == rawDrivePath.isEmpty else { return }
        let drive = driveName.isEmpty
            ? nil
            : "\(driveName):\((rawDrivePath as NSString).expandingTildeInPath)"

        let result = RDPSessionFormResult(
            user: user,
            password: password,
            domain: domain.isEmpty ? nil : domain,
            security: security,
            ignoreCert: ignoreCertSwitch.state == .on,
            width: display.width,
            height: display.height,
            quality: display.quality,
            fitsWindow: display.fitsWindow,
            drive: drive,
            usbDevices: ignoreCertSwitch.state == .on ? [] : usbCapabilityView?.selectedDevices ?? []
        )
        if drive != nil {
            guard let selected = result.selectedDrive,
                  pickedFolder?.path != rawDrivePath || pickedFolder?.drive?.matchesDirectory(selected) == true else {
                validationHint.stringValue = "共享目录已变化或无法访问，请重新选择或移除目录。"
                validationHint.textColor = .systemRed
                return
            }
        }
        completionHandler(result)
    }

    @objc private func cancelPressed() {
        completionHandler(nil)
    }
}

// MARK: - Sheet 弹出辅助

public extension RDPSessionFormViewController {
    /// 以 sheet 方式弹出表单。completionHandler 在主线程回调。
    @MainActor
    static func present(
        on window: NSWindow,
        prefill: RDPSessionFormPrefill,
        completionHandler: @escaping (RDPSessionFormResult?) -> Void
    ) {
        var completed = false
        let size = compactSize
        let sheet = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sheet.title = "RDP 远程桌面"
        sheet.isReleasedWhenClosed = false
        sheet.center()

        let controller = RDPSessionFormViewController(
            prefill: prefill
        ) { [weak window, weak sheet] result in
            guard !completed else { return }
            completed = true
            if let sheet { window?.endSheet(sheet) }
            completionHandler(result)
        }
        // Control targets are weak. The sheet must own the controller until
        // the user connects or cancels, without a closure cycle back to it.
        sheet.contentViewController = controller
        sheet.setContentSize(controller.contentSize(for: window))
        sheet.initialFirstResponder = controller.initialField

        window.beginSheet(sheet) { _ in
            if !completed {
                completed = true
                completionHandler(nil)
            }
        }
    }

    /// 只预填用户名的兼容入口。
    @MainActor
    static func present(
        on window: NSWindow,
        prefillUser: String = "",
        completionHandler: @escaping (RDPSessionFormResult?) -> Void
    ) {
        present(
            on: window,
            prefill: RDPSessionFormPrefill(user: prefillUser),
            completionHandler: completionHandler
        )
    }
}

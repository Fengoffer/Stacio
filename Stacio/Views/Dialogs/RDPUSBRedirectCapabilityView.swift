import AppKit
import StacioCoreBindings

final class RDPUSBRedirectCapabilityView: NSView {
    private static let defaultMessage = "仅共享本次选中的设备。远程 Windows 需要允许 USB 重定向。"
    static let certificateMessage = "验证服务器证书后才能重定向 USB。关闭“忽略证书”可启用设备选择。"
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private var choices: [(button: NSButton, selection: RdpUsbSelection?)] = []

    var onChange: (() -> Void)?

    @objc private func selectionChanged() { onChange?() }

    var selectedDevices: [RdpUsbSelection] {
        choices.compactMap { $0.button.isEnabled && $0.button.state == .on ? $0.selection : nil }
    }

    init(devices: [RDPUSBDeviceInfo], selected: [RdpUsbSelection] = [], showsHeading: Bool = true) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("Stacio.RDP.usbCapability")
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        StacioDesignSystem.setLayerBorderColor(self, color: StacioDesignSystem.theme.separatorColor)

        let title = NSTextField(labelWithString: "USB 设备重定向")
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        title.textColor = StacioDesignSystem.theme.primaryTextColor

        styleWrappingLabel(explanation)
        explanation.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.usbExplanation")

        let distinct = Dictionary(grouping: devices.compactMap { $0.redirectionSelection }, by: Self.deviceKey)
        let models = Dictionary(grouping: devices, by: \.vendorProductDescription)

        let deviceViews: [NSView]
        if devices.isEmpty {
            let empty = wrappingLabel("未检测到可用的 USB 设备。")
            empty.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.usbEmpty")
            deviceViews = [empty]
        } else {
            deviceViews = devices.map { device in
                let selection = device.redirectionSelection.flatMap {
                    distinct[Self.deviceKey($0)]?.count == 1 ? $0 : nil
                }
                var title = "\(device.productName) [\(device.category.displayName)] · \(device.vendorProductDescription)"
                if let selection, (models[device.vendorProductDescription]?.count ?? 0) > 1 {
                    title = "\(selection.serial) · \(device.productName) · \(device.vendorProductDescription)"
                }
                let checkbox = NSButton(
                    checkboxWithTitle: title,
                    target: self,
                    action: #selector(selectionChanged)
                )
                checkbox.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.usbDevice.\(device.identifier)")
                if let selection, selected.contains(where: { Self.deviceKey($0) == Self.deviceKey(selection) }) {
                    checkbox.state = .on
                }
                checkbox.lineBreakMode = .byTruncatingTail
                checkbox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                choices.append((checkbox, selection))
                return checkbox
            }
        }

        let alternative = wrappingLabel("没有唯一序列号的设备无法选择。USB 存储可通过共享目录访问。")
        alternative.identifier = NSUserInterfaceItemIdentifier("Stacio.RDP.usbAlternative")

        let headings = showsHeading ? [title, explanation] : [explanation]
        let stack = NSStackView(views: headings + deviceViews + (devices.isEmpty ? [] : [alternative]))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            explanation.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        for row in stack.arrangedSubviews where row !== explanation && row !== title {
            row.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
        requireVerifiedCertificate(true)
    }

    private struct DeviceKey: Hashable {
        let vendor: UInt16
        let product: UInt16
        let serial: [UInt8]
    }

    private static func deviceKey(_ device: RdpUsbSelection) -> DeviceKey {
        // Rust matches raw UTF-8 bytes with ASCII-only case folding.
        let serial = device.serial.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 }
        return DeviceKey(vendor: device.vendorId, product: device.productId, serial: serial)
    }

    func requireVerifiedCertificate(_ verifiesCertificate: Bool) {
        explanation.stringValue = verifiesCertificate ? Self.defaultMessage : Self.certificateMessage
        for (button, selection) in choices {
            button.isEnabled = verifiesCertificate && selection != nil
            if !button.isEnabled {
                button.state = .off
            }
            button.toolTip = selection == nil ? "设备没有可唯一识别的序列号" : button.title
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func wrappingLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        styleWrappingLabel(label)
        return label
    }

    private func styleWrappingLabel(_ label: NSTextField) {
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = StacioDesignSystem.theme.secondaryTextColor
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
    }
}

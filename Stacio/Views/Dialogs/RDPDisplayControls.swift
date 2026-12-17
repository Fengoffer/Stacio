import AppKit

@MainActor
enum RDPFormLayout {
    static let sizeHint = "宽度和高度应为 1 至 \(RDPDisplaySettings.dimensions.upperBound) 之间的整数。"

    static func row(_ label: String, _ control: NSView, fill: Bool = true) -> NSStackView {
        let title = NSTextField(labelWithString: label)
        title.alignment = .right
        title.font = .systemFont(ofSize: NSFont.systemFontSize)
        title.textColor = .labelColor
        title.widthAnchor.constraint(equalToConstant: 82).isActive = true
        let row = NSStackView(views: [title, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false
        if fill {
            control.trailingAnchor.constraint(equalTo: row.trailingAnchor).isActive = true
            control.setContentHuggingPriority(.defaultLow, for: .horizontal)
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        } else {
            row.addArrangedSubview(NSView())
        }
        return row
    }
}

/// The session editor and the one-time options sheet use the same dimensions and validation.
@MainActor
final class RDPDisplayControls: NSObject, NSTextFieldDelegate {
    private let width = NSTextField()
    private let height = NSTextField()
    private let automatic = NSButton(checkboxWithTitle: "适应窗口", target: nil, action: nil)
    let resolution = NSStackView()
    let quality = NSPopUpButton()
    var onChange: (() -> Void)?
    var automaticSize: CGSize?
    private var manualSize: (width: String, height: String)?

    init(prefix: String) {
        super.init()
        for (field, key, label) in [(width, "width", "宽度"), (height, "height", "高度")] {
            StacioDesignSystem.styleTextField(field)
            field.identifier = NSUserInterfaceItemIdentifier("\(prefix).\(key)")
            field.setAccessibilityIdentifier("\(prefix).\(key)")
            field.setAccessibilityLabel(label)
            field.placeholderString = label
            field.alignment = .center
            field.delegate = self
            field.cell?.usesSingleLineMode = true
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let separator = NSTextField(labelWithString: "×")
        separator.textColor = .secondaryLabelColor
        separator.setContentHuggingPriority(.required, for: .horizontal)
        resolution.orientation = .horizontal
        resolution.alignment = .centerY
        resolution.spacing = 8
        automatic.identifier = NSUserInterfaceItemIdentifier("\(prefix).fitsWindow")
        automatic.setAccessibilityIdentifier("\(prefix).fitsWindow")
        automatic.toolTip = "按窗口和显示器的实际像素连接，支持 Retina 显示器"
        automatic.target = self
        automatic.action = #selector(toggleAutomatic)
        automatic.setContentCompressionResistancePriority(.required, for: .horizontal)
        [width, separator, height, automatic].forEach(resolution.addArrangedSubview)
        width.widthAnchor.constraint(equalTo: height.widthAnchor).isActive = true
        StacioDesignSystem.stylePopupButton(quality)
        quality.identifier = NSUserInterfaceItemIdentifier("\(prefix).quality")
        quality.setAccessibilityIdentifier("\(prefix).quality")
        quality.setAccessibilityLabel("画质")
        quality.addItems(withTitles: ["1（最低）", "2", "3", "4", "5（弱网）", "6", "7（默认）", "8", "9", "10（最高）"])
        apply(RDPDisplaySettings())
    }

    func apply(_ settings: RDPDisplaySettings) {
        manualSize = nil
        width.stringValue = String(settings.width)
        height.stringValue = String(settings.height)
        quality.selectItem(at: settings.quality - 1)
        automatic.state = settings.fitsWindow ? .on : .off
        updateFields()
    }

    var settings: RDPDisplaySettings? {
        guard let w = Int((manualSize?.width ?? width.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)),
              let h = Int((manualSize?.height ?? height.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)),
              RDPDisplaySettings.dimensions.contains(w), RDPDisplaySettings.dimensions.contains(h),
              RDPDisplaySettings.qualities.contains(quality.indexOfSelectedItem + 1) else { return nil }
        var result = RDPDisplaySettings()
        result.width = w
        result.height = h
        result.quality = quality.indexOfSelectedItem + 1
        result.fitsWindow = automatic.state == .on
        return result
    }

    private func updateFields() {
        width.isEnabled = automatic.state != .on
        height.isEnabled = width.isEnabled
        if automatic.state == .on, let automaticSize {
            manualSize = (width.stringValue, height.stringValue)
            width.stringValue = String(Int(automaticSize.width))
            height.stringValue = String(Int(automaticSize.height))
        } else if let manualSize {
            width.stringValue = manualSize.width
            height.stringValue = manualSize.height
            self.manualSize = nil
        }
    }

    @objc private func toggleAutomatic() {
        if automatic.state == .on, settings == nil {
            width.stringValue = String(RDPDisplaySettings().width)
            height.stringValue = String(RDPDisplaySettings().height)
        }
        updateFields()
        onChange?()
    }

    func controlTextDidChange(_ obj: Notification) {
        onChange?()
    }
}

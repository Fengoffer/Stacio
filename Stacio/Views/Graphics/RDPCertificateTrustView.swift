import AppKit

/// A decision belongs to the failed dial's pane. No application-wide trust
/// store, queued sheets or modal run loop while other desktops are active.
final class RDPCertificateTrustView: NSView {
    private var decision: ((Bool) -> Void)?

    init(challenge: RDPCertificateChallenge, decision: @escaping (Bool) -> Void) {
        self.decision = decision
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        StacioDesignSystem.applyWorkspaceSurface(self)
        let changed = challenge.issue == .changed
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: changed ? "exclamationmark.shield.fill" : "lock.trianglebadge.exclamationmark",
                             accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 32, weight: .regular)
        icon.contentTintColor = changed ? .systemRed : .systemOrange

        let title = NSTextField(labelWithString: changed ? "远程桌面证书已更改" : "确认远程桌面证书")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        let host = challenge.host.contains(":") && !challenge.host.hasPrefix("[") ? "[\(challenge.host)]" : challenge.host
        let endpoint = NSTextField(wrappingLabelWithString: "\(host):\(challenge.port)")
        endpoint.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        endpoint.isSelectable = true
        endpoint.lineBreakMode = .byCharWrapping
        let detail = NSTextField(wrappingLabelWithString: challenge.reason + "\n核对 SHA-256 指纹后，仅在此标签页信任。")
        detail.textColor = .secondaryLabelColor
        let fingerprint = NSTextField(wrappingLabelWithString: Self.fingerprint(challenge.sha256))
        fingerprint.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        fingerprint.isSelectable = true
        fingerprint.setAccessibilityLabel("SHA-256 证书指纹")
        fingerprint.setAccessibilityIdentifier("Stacio.RDP.certificate.fingerprint")

        let cancel = NSButton(title: "取消", target: self, action: #selector(decline))
        cancel.setAccessibilityIdentifier("Stacio.RDP.certificate.cancel")
        let trust = NSButton(title: "信任并连接", target: self, action: #selector(approve))
        trust.setAccessibilityIdentifier("Stacio.RDP.certificate.trust")
        for button in [cancel, trust] {
            StacioDesignSystem.styleSheetButton(button)
            button.controlSize = .large
        }
        trust.bezelColor = .controlAccentColor
        let actions = NSStackView(views: [cancel, trust])
        actions.alignment = .centerY
        actions.spacing = 12
        let stack = NSStackView(views: [icon, title, endpoint, detail, fingerprint, actions])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(5, after: title)
        stack.setCustomSpacing(18, after: fingerprint)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for field in [endpoint, detail, fingerprint] {
            field.alignment = .center
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        let width = stack.widthAnchor.constraint(equalToConstant: 430)
        width.priority = NSLayoutConstraint.Priority(500)
        let limit = stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32)
        limit.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            width, limit,
            cancel.widthAnchor.constraint(equalTo: trust.widthAnchor),
            trust.widthAnchor.constraint(greaterThanOrEqualToConstant: 108),
            cancel.heightAnchor.constraint(equalToConstant: 32),
            trust.heightAnchor.constraint(equalTo: cancel.heightAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        StacioDesignSystem.refreshDynamicLayerColors(in: self)
    }

    private static func fingerprint(_ digest: Data) -> String {
        let bytes = digest.map { String(format: "%02X", $0) }
        return stride(from: 0, to: bytes.count, by: 16).map { row in
            stride(from: row, to: min(row + 16, bytes.count), by: 4).map { group in
                bytes.dropFirst(group).prefix(4).joined()
            }.joined(separator: " ")
        }.joined(separator: "\n")
    }

    @objc private func decline() { resolve(false) }
    @objc private func approve() { resolve(true) }

    private func resolve(_ approved: Bool) {
        let reply = decision
        decision = nil
        reply?(approved)
    }
}

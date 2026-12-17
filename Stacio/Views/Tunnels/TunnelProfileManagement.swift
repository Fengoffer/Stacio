import AppKit
import StacioCoreBindings

public protocol TunnelProfileStoring {
    var databaseIdentity: String? { get }
    func listProfiles() throws -> [TunnelProfile]
    func saveProfile(_ profile: TunnelProfile) throws
    func listProfileRecords() throws -> [TunnelProfileRecord]
    func saveProfileRecord(_ record: TunnelProfileRecord) throws
    func insertProfileRecordIfAbsent(_ record: TunnelProfileRecord) throws -> Bool
    func deleteProfile(id: String) throws
}

public extension TunnelProfileStoring {
    var databaseIdentity: String? { nil }

    /// 便利默认实现：从 record 列表提取 profile。
    /// 遵循类型应实现 listProfileRecords()，此方法自动可用。
    func listProfiles() throws -> [TunnelProfile] {
        try listProfileRecords().map(\.profile)
    }

    /// 便利默认实现：将 profile 包装为 record 后保存。
    /// 遵循类型应实现 saveProfileRecord(_:)，此方法自动可用。
    func saveProfile(_ profile: TunnelProfile) throws {
        try saveProfileRecord(TunnelProfileRecord(profile: profile, sessionId: nil, endpointSessionId: nil))
    }
}

public protocol TunnelEndpointSessionStoring {
    func listFolders() throws -> [SessionFolder]
    func listSessions(folderID: String?) throws -> [SessionRecord]
}

extension CoreBridgeSessionSidebarStore: TunnelEndpointSessionStoring {}

public enum TunnelEndpointSessionResolutionError: Error, Equatable {
    case missingSession
    case unsupportedProtocol(String)
    case missingCredential
    case invalidPort(UInt32)
}

public protocol TunnelEndpointSessionResolving {
    func resolveEndpointSession(id: String) throws -> SessionRecord
    func configJSON(id: String, databasePath: String) throws -> String?
}

public final class StoredTunnelEndpointSessionResolver: TunnelEndpointSessionResolving {
    private let store: TunnelEndpointSessionStoring

    public init(store: TunnelEndpointSessionStoring) {
        self.store = store
    }

    func desktopSnapshot(databasePath: String) throws -> TunnelEndpointSessionResolving {
        guard store is CoreBridgeSessionSidebarStore else { return self }
        return try DesktopRouteCatalog(databasePath: databasePath)
    }

    public func configJSON(id: String, databasePath: String) throws -> String? {
        try CoreBridge.getSessionConfigJSON(databasePath: databasePath, id: id)
    }

    public func resolveEndpointSession(id: String) throws -> SessionRecord {
        let rootSessions = try store.listSessions(folderID: nil)
        if let session = rootSessions.first(where: { $0.id == id }) {
            return session
        }

        for folder in try store.listFolders() {
            if let session = try store.listSessions(folderID: folder.id).first(where: { $0.id == id }) {
                return session
            }
        }

        throw TunnelEndpointSessionResolutionError.missingSession
    }
}

public struct TunnelEndpointSession: Equatable {
    public let id: String
    public let title: String
    public let folderName: String?
    public let protocolName: String
    public let host: String
    public let port: UInt16
    public let username: String?

    public init?(session: SessionRecord) {
        self.init(session: session, folderName: nil)
    }

    public init?(session: SessionRecord, folderName: String?) {
        let normalizedProtocol = session.protocol.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedProtocol == "ssh" || normalizedProtocol == "sftp" || normalizedProtocol == "scp",
              session.port > 0,
              session.port <= UInt32(UInt16.max)
        else {
            return nil
        }

        let host = session.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            return nil
        }

        let username = session.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = Self.endpointText(host: host, port: UInt16(session.port), username: username)
        let name = session.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFolderName = folderName?.trimmingCharacters(in: .whitespacesAndNewlines)

        self.id = session.id
        let sessionTitle = name.isEmpty ? endpoint : "\(name) - \(endpoint)"
        self.title = if let normalizedFolderName, !normalizedFolderName.isEmpty {
            "\(normalizedFolderName) / \(sessionTitle)"
        } else {
            sessionTitle
        }
        self.folderName = normalizedFolderName
        self.protocolName = normalizedProtocol
        self.host = host
        self.port = UInt16(session.port)
        self.username = username?.isEmpty == true ? nil : username
    }

    public static func selectable(from sessions: [SessionRecord]) -> [TunnelEndpointSession] {
        sessions.compactMap(TunnelEndpointSession.init(session:))
    }

    public func applyEndpoint(to profile: TunnelProfile) -> TunnelProfile {
        TunnelProfile(
            id: profile.id,
            kind: profile.kind,
            localHost: profile.localHost,
            localPort: profile.localPort,
            remoteHost: host,
            remotePort: port
        )
    }

    private static func endpointText(host: String, port: UInt16, username: String?) -> String {
        if let username, !username.isEmpty {
            return "\(username)@\(host):\(port)"
        }
        return "\(host):\(port)"
    }
}

public final class CoreBridgeTunnelProfileStore: TunnelProfileStoring {
    private let databasePath: String
    private let sessionID: String?

    public init(databasePath: String, sessionID: String? = nil) {
        self.databasePath = databasePath
        self.sessionID = sessionID
    }

    public var databaseIdentity: String? { URL(fileURLWithPath: databasePath).standardizedFileURL.path }

    public func listProfileRecords() throws -> [TunnelProfileRecord] {
        let profiles = try CoreBridge.listTunnelProfileRecords(databasePath: databasePath, sessionID: sessionID)
        let desktops = try DesktopSessionRoute.records(databasePath: databasePath).filter { sessionID == nil || $0.sessionId == sessionID }
        return profiles + desktops
    }

    public func listProfiles() throws -> [TunnelProfile] {
        try CoreBridge.listTunnelProfiles(databasePath: databasePath, sessionID: sessionID)
    }

    public func saveProfileRecord(_ record: TunnelProfileRecord) throws {
        let storedRecord = TunnelProfileRecord(
            profile: record.profile,
            sessionId: sessionID ?? record.sessionId,
            endpointSessionId: record.endpointSessionId
        )
        try CoreBridge.saveTunnelProfileRecord(
            databasePath: databasePath,
            record: storedRecord
        )
    }

    public func insertProfileRecordIfAbsent(_ record: TunnelProfileRecord) throws -> Bool {
        let stored = TunnelProfileRecord(profile: record.profile, sessionId: sessionID ?? record.sessionId,
                                        endpointSessionId: record.endpointSessionId)
        return try StacioCoreBindings.insertTunnelProfileRecord(databasePath: databasePath, record: stored)
    }

    public func saveProfile(_ profile: TunnelProfile) throws {
        try CoreBridge.saveTunnelProfile(
            databasePath: databasePath,
            sessionID: sessionID,
            profile: profile
        )
    }

    public func deleteProfile(id: String) throws {
        try CoreBridge.deleteTunnelProfile(databasePath: databasePath, profileID: id)
    }
}

public struct TunnelProfileEditResult: Equatable {
    public let profile: TunnelProfile
    public let endpointSessionID: String?

    public init(profile: TunnelProfile, endpointSessionID: String?) {
        self.profile = profile
        self.endpointSessionID = endpointSessionID
    }
}

@MainActor
public protocol TunnelProfileEditing {
    func makeTunnelProfile(
        existingRecord: TunnelProfileRecord?,
        existingProfiles: [TunnelProfile],
        endpointSessions: [TunnelEndpointSession],
        parentWindow: NSWindow?
    ) -> TunnelProfileEditResult?
}

@MainActor
public final class AppKitTunnelProfileEditor: TunnelProfileEditing {
    public init() {}

    public func makeTunnelProfile(
        existingRecord: TunnelProfileRecord?,
        existingProfiles: [TunnelProfile],
        endpointSessions: [TunnelEndpointSession],
        parentWindow: NSWindow?
    ) -> TunnelProfileEditResult? {
        let controller = TunnelProfileEditorWindowController(
            existingRecord: existingRecord,
            existingProfiles: existingProfiles,
            endpointSessions: endpointSessions
        )
        return controller.runModal(parentWindow: parentWindow)
    }
}

@MainActor
public protocol TunnelProfileDeletionConfirming {
    func shouldDeleteTunnelProfiles(_ profiles: [TunnelProfile], parentWindow: NSWindow?) -> Bool
}

@MainActor
public final class AppKitTunnelProfileDeletionConfirmation: TunnelProfileDeletionConfirming {
    public init() {}

    public func shouldDeleteTunnelProfiles(_ profiles: [TunnelProfile], parentWindow: NSWindow?) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = profiles.count == 1 ? L10n.Tunnels.deleteOneTitle : L10n.Tunnels.deleteManyTitle
        alert.informativeText = profiles.count == 1
            ? L10n.Tunnels.deleteOneMessage
            : L10n.Tunnels.deleteManyMessage(profiles.count)
        alert.addButton(withTitle: L10n.Common.delete)
        alert.addButton(withTitle: L10n.Common.cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

enum TunnelQuickAddProfileBuilder {
    static func makeResult(
        kind: TunnelKind,
        localPortText: String,
        targetText: String,
        remarkText: String,
        existingProfiles: [TunnelProfile]
    ) -> TunnelProfileEditResult? {
        let localPortText = localPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let localPort = UInt16(localPortText), localPort > 0 else {
            return nil
        }

        let endpoint = kind == .dynamic ? nil : parseEndpoint(targetText)
        if kind != .dynamic && endpoint == nil {
            return nil
        }

        let id = uniqueID(
            remarkText: remarkText,
            kind: kind,
            localPort: localPort,
            existingProfiles: existingProfiles
        )
        let profile: TunnelProfile
        switch kind {
        case .local:
            guard let endpoint else { return nil }
            profile = TunnelProfile(
                id: id,
                kind: kind,
                localHost: "127.0.0.1",
                localPort: localPort,
                remoteHost: endpoint.host,
                remotePort: endpoint.port
            )
        case .remote:
            guard let endpoint else { return nil }
            profile = TunnelProfile(
                id: id,
                kind: kind,
                localHost: "127.0.0.1",
                localPort: localPort,
                remoteHost: endpoint.host,
                remotePort: endpoint.port
            )
        case .dynamic:
            profile = TunnelProfile(
                id: id,
                kind: kind,
                localHost: "127.0.0.1",
                localPort: localPort,
                remoteHost: dynamicPlaceholderRemoteHost,
                remotePort: localPort
            )
        }
        return TunnelProfileEditResult(profile: profile, endpointSessionID: nil)
    }

    private static func parseEndpoint(_ text: String) -> (host: String, port: UInt16)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return nil
        }

        if text.hasPrefix("["),
           let closingBracket = text.firstIndex(of: "]") {
            let host = String(text[text.index(after: text.startIndex)..<closingBracket])
            let suffix = text[text.index(after: closingBracket)...]
            guard suffix.hasPrefix(":"),
                  let port = UInt16(suffix.dropFirst()), port > 0,
                  !host.isEmpty
            else {
                return nil
            }
            return (host, port)
        }

        guard let separator = text.lastIndex(of: ":") else {
            return nil
        }
        let host = String(text[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = String(text[text.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let port = UInt16(portText), port > 0 else {
            return nil
        }
        return (host, port)
    }

    private static func uniqueID(
        remarkText: String,
        kind: TunnelKind,
        localPort: UInt16,
        existingProfiles: [TunnelProfile]
    ) -> String {
        let preferredSlug = slug(remarkText)
        let fallbackSlug = "\(kindSlug(kind))_\(localPort)"
        let base = preferredSlug.isEmpty ? fallbackSlug : preferredSlug
        let existingIDs = Set(existingProfiles.map(\.id))
        var candidate = "tun_\(base)"
        var suffix = 2
        while existingIDs.contains(candidate) {
            candidate = "tun_\(base)_\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private static func slug(_ text: String) -> String {
        let scalars = text.lowercased().unicodeScalars.map { scalar -> Character in
            switch scalar.value {
            case 48...57, 97...122:
                return Character(scalar)
            default:
                return "_"
            }
        }
        return String(scalars)
            .split(separator: "_")
            .joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    private static func kindSlug(_ kind: TunnelKind) -> String {
        switch kind {
        case .local: "local"
        case .remote: "remote"
        case .dynamic: "dynamic"
        }
    }

    static let dynamicPlaceholderRemoteHost = "socks"
}

@MainActor
final class TunnelQuickAddViewController: NSViewController {
    private enum Layout {
        static let width: CGFloat = 320
        static let height: CGFloat = 232
        static let inset: CGFloat = 18
    }

    private let existingProfiles: [TunnelProfile]
    private let desktop: SessionRecord?
    private let gateways: [TunnelEndpointSession]
    private let preferredGatewayID: String?
    private let kindPopup = NSPopUpButton()
    private let gatewayPopup = NSPopUpButton()
    private var displayedKind: TunnelKind = .local
    private var targetsByKind: [TunnelKind: String] = [:]
    private let localPortField = NSTextField(string: "")
    private let targetField = NSTextField(string: "")
    private var targetCaption: NSTextField?
    private let remarkField = NSTextField(string: "")
    private let validationLabel = NSTextField(labelWithString: "请填写有效的端口和目标。")
    private let createButton = NSButton(title: "创建并启动", target: nil, action: nil)

    var onCreate: ((TunnelProfileEditResult) -> Void)?

    init(existingProfiles: [TunnelProfile], desktop: SessionRecord? = nil,
         gateways: [TunnelEndpointSession] = [], preferredGatewayID: String? = nil) {
        self.existingProfiles = existingProfiles
        self.desktop = desktop
        self.gateways = gateways
        self.preferredGatewayID = preferredGatewayID
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let height = Layout.height + (desktop == nil ? 0 : 30)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: Layout.width, height: height))
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        StacioDesignSystem.setLayerBackgroundColor(container, color: StacioDesignSystem.theme.windowBackgroundColor)
        container.setAccessibilityIdentifier("Stacio.Tunnels.quickAddPopover")

        let titleLabel = NSTextField(labelWithString: "快速新建隧道")
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        titleLabel.textColor = StacioDesignSystem.theme.primaryTextColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        configureControls()
        let targetRow = Self.gridViews(label: "目标", control: targetField)
        targetCaption = targetRow.first as? NSTextField
        var fields = [
            Self.gridViews(label: "类型", control: kindPopup),
            Self.gridViews(label: "本地端口", control: localPortField),
            targetRow,
            Self.gridViews(label: "备注", control: remarkField)
        ]
        if desktop != nil { fields.insert(Self.gridViews(label: "SSH 网关", control: gatewayPopup), at: 1) }
        let grid = NSGridView(views: fields)
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.xPlacement = .fill
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.column(at: 0).width = 68
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill

        validationLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        validationLabel.textColor = StacioDesignSystem.theme.dangerColor
        validationLabel.isHidden = true
        validationLabel.translatesAutoresizingMaskIntoConstraints = false

        createButton.target = self
        createButton.action = #selector(createPressed(_:))
        createButton.setAccessibilityIdentifier("Stacio.Tunnels.quickAdd.create")
        createButton.translatesAutoresizingMaskIntoConstraints = false
        StacioDesignSystem.styleSheetButton(createButton, isDefault: true)

        container.addSubview(titleLabel)
        container.addSubview(grid)
        container.addSubview(validationLabel)
        container.addSubview(createButton)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: Layout.width),
            container.heightAnchor.constraint(equalToConstant: height),

            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Layout.inset),
            titleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Layout.inset),
            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),

            grid.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            grid.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 14),

            validationLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor, constant: 78),
            validationLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            validationLabel.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 8),

            createButton.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            createButton.topAnchor.constraint(greaterThanOrEqualTo: validationLabel.bottomAnchor, constant: 10),
            createButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            createButton.widthAnchor.constraint(equalToConstant: 104),
            createButton.heightAnchor.constraint(equalToConstant: 30)
        ])

        view = container
        updateTargetPlaceholder()
        if let desktop {
            let host = desktop.host.contains(":") && !desktop.host.hasPrefix("[") ? "[\(desktop.host)]" : desktop.host
            targetField.stringValue = "\(host):\(desktop.port)"
        }
    }

    private func configureControls() {
        ["本地", "远端", "动态"].forEach(kindPopup.addItem(withTitle:))
        kindPopup.target = self
        kindPopup.action = #selector(kindChanged(_:))
        kindPopup.setAccessibilityIdentifier("Stacio.Tunnels.quickAdd.kind")
        StacioDesignSystem.stylePopupButton(kindPopup)
        if desktop != nil {
            gatewayPopup.addItem(withTitle: "请选择已保存的 SSH 网关")
            for gateway in gateways {
                let item = NSMenuItem(title: gateway.title, action: nil, keyEquivalent: "")
                item.representedObject = gateway.id
                gatewayPopup.menu?.addItem(item)
            }
            if let preferredGatewayID, gatewayPopup.indexOfItem(withRepresentedObject: preferredGatewayID) >= 0 {
                gatewayPopup.selectItem(at: gatewayPopup.indexOfItem(withRepresentedObject: preferredGatewayID))
            }
            gatewayPopup.cell?.lineBreakMode = .byTruncatingMiddle
            gatewayPopup.setAccessibilityIdentifier("Stacio.Tunnels.quickAdd.gateway")
            StacioDesignSystem.stylePopupButton(gatewayPopup)
        }

        localPortField.placeholderString = "18080"
        targetField.placeholderString = "db.internal:5432"
        remarkField.placeholderString = "api / db / socks"
        [localPortField, targetField, remarkField].forEach { field in
            field.cell?.usesSingleLineMode = true
            field.isEditable = true
            field.isSelectable = true
            StacioDesignSystem.styleCompactTextField(field)
        }
        localPortField.setAccessibilityIdentifier("Stacio.Tunnels.quickAdd.localPort")
        targetField.setAccessibilityIdentifier("Stacio.Tunnels.quickAdd.target")
        remarkField.setAccessibilityIdentifier("Stacio.Tunnels.quickAdd.remark")
    }

    @objc private func kindChanged(_ sender: NSPopUpButton) {
        guard displayedKind != selectedKind else { return }
        if displayedKind != .dynamic { targetsByKind[displayedKind] = targetField.stringValue }
        displayedKind = selectedKind
        targetField.stringValue = targetsByKind[displayedKind] ?? ""
        updateTargetPlaceholder()
    }

    @objc private func createPressed(_ sender: NSButton) {
        let gateway = gatewayPopup.selectedItem?.representedObject as? String
        if desktop != nil, gateway == nil {
            validationLabel.stringValue = gateways.isEmpty ? "请先保存一个 SSH 网关会话。" : "请选择 SSH 网关。"
            validationLabel.isHidden = false
            return
        }
        guard let result = TunnelQuickAddProfileBuilder.makeResult(
            kind: selectedKind,
            localPortText: localPortField.stringValue,
            targetText: targetField.stringValue,
            remarkText: remarkField.stringValue,
            existingProfiles: existingProfiles
        ) else {
            validationLabel.stringValue = "请填写有效的端口和目标。"
            validationLabel.isHidden = false
            return
        }
        validationLabel.isHidden = true
        onCreate?(TunnelProfileEditResult(profile: result.profile, endpointSessionID: gateway))
    }

    private var selectedKind: TunnelKind {
        switch kindPopup.indexOfSelectedItem {
        case 1: .remote
        case 2: .dynamic
        default: .local
        }
    }

    private func updateTargetPlaceholder() {
        switch selectedKind {
        case .local:
            targetCaption?.stringValue = "目标"
            targetField.isEnabled = true
            targetField.placeholderString = "db.internal:5432"
        case .remote:
            targetCaption?.stringValue = "远端监听"
            targetField.isEnabled = true
            targetField.placeholderString = "0.0.0.0:19000"
        case .dynamic:
            targetCaption?.stringValue = "目标"
            targetField.isEnabled = false
            targetField.stringValue = ""
            targetField.placeholderString = "SOCKS5 动态转发不需要目标"
        }
    }

    private static func gridViews(label: String, control: NSView) -> [NSView] {
        let labelView = NSTextField(labelWithString: label)
        labelView.alignment = .right
        labelView.font = .systemFont(ofSize: NSFont.systemFontSize)
        labelView.textColor = StacioDesignSystem.theme.secondaryTextColor
        labelView.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return [labelView, control]
    }
}

@MainActor
final class TunnelProfileEditorViewController: NSViewController {
    fileprivate enum Layout {
        static let width: CGFloat = 560
        static let height: CGFloat = 470
        static let horizontalInset: CGFloat = 24
    }

    private let existingRecord: TunnelProfileRecord?
    private let existingProfiles: [TunnelProfile]
    private let form: TunnelProfileForm
    private let saveButton = NSButton(title: L10n.Common.save, target: nil, action: nil)
    private let cancelButton = NSButton(title: L10n.Common.cancel, target: nil, action: nil)
    private let validationLabel = NSTextField(labelWithString: "请填写完整且唯一的隧道配置。")

    var onSave: ((TunnelProfileEditResult) -> Void)?
    var onCancel: (() -> Void)?

    init(
        existingRecord: TunnelProfileRecord?,
        existingProfiles: [TunnelProfile],
        endpointSessions: [TunnelEndpointSession]
    ) {
        self.existingRecord = existingRecord
        self.existingProfiles = existingProfiles
        form = TunnelProfileForm(existingRecord: existingRecord, endpointSessions: endpointSessions)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let container = StacioAppearanceRefreshView(frame: NSRect(x: 0, y: 0, width: Layout.width, height: Layout.height))
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        StacioDesignSystem.setLayerBackgroundColor(container, color: NSColor.windowBackgroundColor)
        container.setAccessibilityIdentifier("Stacio.Tunnels.editorSheet")

        let titleLabel = NSTextField(labelWithString: existingRecord == nil ? L10n.Tunnels.addTitle : L10n.Tunnels.editTitle)
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = StacioDesignSystem.theme.primaryTextColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let messageLabel = NSTextField(wrappingLabelWithString: "SSH/SCP 会话端点只负责登录；本地、远端字段是隧道转发地址。Stacio 会用内置 SSH 引擎创建隧道。")
        messageLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        messageLabel.textColor = StacioDesignSystem.theme.secondaryTextColor
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.maximumNumberOfLines = 2
        messageLabel.preferredMaxLayoutWidth = Layout.width - (Layout.horizontalInset * 2)
        messageLabel.setAccessibilityIdentifier("Stacio.Tunnels.editorHint")
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        form.view.translatesAutoresizingMaskIntoConstraints = false

        validationLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        validationLabel.textColor = StacioDesignSystem.theme.dangerColor
        validationLabel.isHidden = true
        validationLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.target = self
        cancelButton.action = #selector(cancelButtonPressed(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.setAccessibilityIdentifier("Stacio.Tunnels.cancel")
        StacioDesignSystem.styleSheetButton(cancelButton)

        saveButton.target = self
        saveButton.action = #selector(saveButtonPressed(_:))
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        saveButton.setAccessibilityIdentifier("Stacio.Tunnels.save")
        StacioDesignSystem.styleSheetButton(saveButton, isDefault: true)

        let footer = NSStackView(views: [NSView(), cancelButton, saveButton])
        footer.orientation = .horizontal
        footer.spacing = 8
        footer.alignment = .centerY
        footer.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(titleLabel)
        container.addSubview(messageLabel)
        container.addSubview(form.view)
        container.addSubview(validationLabel)
        container.addSubview(footer)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: Layout.width),
            container.heightAnchor.constraint(equalToConstant: Layout.height),

            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Layout.horizontalInset),
            titleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Layout.horizontalInset),
            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 22),

            messageLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            messageLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            messageLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            messageLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),

            form.view.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            form.view.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            form.view.topAnchor.constraint(equalTo: messageLabel.bottomAnchor, constant: 20),

            validationLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor, constant: 110),
            validationLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            validationLabel.topAnchor.constraint(equalTo: form.view.bottomAnchor, constant: 8),

            footer.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            footer.topAnchor.constraint(greaterThanOrEqualTo: validationLabel.bottomAnchor, constant: 14),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            footer.heightAnchor.constraint(equalToConstant: 32),

            cancelButton.widthAnchor.constraint(equalToConstant: 86),
            saveButton.widthAnchor.constraint(equalToConstant: 86)
        ])

        view = container
    }

    var initialFirstResponder: NSView {
        form.initialFirstResponder
    }

    @objc private func saveButtonPressed(_ sender: NSButton) {
        guard let result = form.profile(existingRecord: existingRecord, existingProfiles: existingProfiles) else {
            validationLabel.isHidden = false
            return
        }
        onSave?(result)
    }

    @objc private func cancelButtonPressed(_ sender: NSButton) {
        onCancel?()
    }
}

@MainActor
private final class TunnelProfileEditorWindowController: NSWindowController, NSWindowDelegate {
    private let editorViewController: TunnelProfileEditorViewController
    private var result: TunnelProfileEditResult?

    init(
        existingRecord: TunnelProfileRecord?,
        existingProfiles: [TunnelProfile],
        endpointSessions: [TunnelEndpointSession]
    ) {
        editorViewController = TunnelProfileEditorViewController(
            existingRecord: existingRecord,
            existingProfiles: existingProfiles,
            endpointSessions: endpointSessions
        )
        let window = NSWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: TunnelProfileEditorViewController.Layout.width,
                height: TunnelProfileEditorViewController.Layout.height
            ),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = existingRecord == nil ? L10n.Tunnels.addTitle : L10n.Tunnels.editTitle
        window.minSize = NSSize(
            width: TunnelProfileEditorViewController.Layout.width,
            height: TunnelProfileEditorViewController.Layout.height
        )
        StacioDesignSystem.applyWindowChrome(window)
        window.contentViewController = editorViewController
        super.init(window: window)
        window.delegate = self

        editorViewController.onSave = { [weak self] result in
            self?.result = result
            NSApplication.shared.stopModal(withCode: .OK)
        }
        editorViewController.onCancel = {
            NSApplication.shared.stopModal(withCode: .cancel)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func runModal(parentWindow: NSWindow?) -> TunnelProfileEditResult? {
        guard let window else {
            return nil
        }

        _ = editorViewController.view
        window.initialFirstResponder = editorViewController.initialFirstResponder
        window.makeFirstResponder(editorViewController.initialFirstResponder)

        if let parentWindow {
            parentWindow.beginSheet(window)
            let response = NSApplication.shared.runModal(for: window)
            parentWindow.endSheet(window)
            window.orderOut(nil)
            return response == .OK ? result : nil
        }

        window.center()
        let response = NSApplication.shared.runModal(for: window)
        window.close()
        return response == .OK ? result : nil
    }

    func windowWillClose(_ notification: Notification) {
        NSApplication.shared.stopModal(withCode: .cancel)
    }
}

@MainActor
private final class TunnelProfileForm: NSObject {
    let view: NSView

    private let idField = NSTextField(string: "")
    private let kindControl = NSSegmentedControl(
        labels: ["本地", "远端", "动态"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let localHostField = NSTextField(string: "")
    private let localPortField = NSTextField(string: "")
    private let remoteHostField = NSTextField(string: "")
    private let remotePortField = NSTextField(string: "")
    private let bindWarningLabel = NSTextField(labelWithString: "监听地址不是 127.0.0.1 时，SOCKS5 代理可能暴露给局域网，请确认只在可信网络中使用。")
    private let endpointPopup = NSPopUpButton()
    private let endpointSessions: [TunnelEndpointSession]
    private weak var formGrid: NSGridView?

    init(existingRecord: TunnelProfileRecord?, endpointSessions: [TunnelEndpointSession]) {
        self.endpointSessions = endpointSessions
        let profile = existingRecord?.profile ?? TunnelProfile(
            id: "tun_\(UUID().uuidString.lowercased())",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "127.0.0.1",
            remotePort: 80
        )

        idField.stringValue = profile.id
        kindControl.selectedSegment = Self.segment(for: profile.kind)
        localHostField.stringValue = profile.localHost
        localPortField.stringValue = String(profile.localPort)
        remoteHostField.stringValue = profile.remoteHost
        remotePortField.stringValue = String(profile.remotePort)

        idField.placeholderString = "tun_prod_api"
        localHostField.placeholderString = "127.0.0.1"
        localPortField.placeholderString = "18080"
        remoteHostField.placeholderString = "db.internal"
        remotePortField.placeholderString = "5432"

        view = Self.makeFormView(
            endpointPopup: endpointPopup,
            idField: idField,
            kindControl: kindControl,
            localHostField: localHostField,
            localPortField: localPortField,
            remoteHostField: remoteHostField,
            remotePortField: remotePortField,
            bindWarningLabel: bindWarningLabel
        )
        super.init()
        idField.isEditable = existingRecord == nil
        kindControl.target = self
        kindControl.action = #selector(kindControlChanged(_:))
        localHostField.target = self
        localHostField.action = #selector(localHostFieldChanged(_:))
        formGrid = view.subviews.compactMap { $0 as? NSGridView }.first
        configureEndpointPopup(existingRecord: existingRecord)
        updateKindDependentFields()
    }

    var initialFirstResponder: NSView {
        localPortField
    }

    func profile(existingRecord: TunnelProfileRecord?, existingProfiles: [TunnelProfile]) -> TunnelProfileEditResult? {
        let id = idField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = kind(for: kindControl.selectedSegment)
        let localHost = localHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteHost = kind == .dynamic
            ? Self.dynamicPlaceholderRemoteHost
            : remoteHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let localPortText = localPortField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let remotePortText = kind == .dynamic ? localPortText : remotePortField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicatesExistingProfile = existingProfiles.contains { profile in
            profile.id == id && profile.id != existingRecord?.profile.id
        }

        guard !id.isEmpty,
              !localHost.isEmpty,
              !remoteHost.isEmpty,
              !duplicatesExistingProfile,
              let localPort = UInt16(localPortText), localPort > 0,
              let remotePort = UInt16(remotePortText), remotePort > 0
        else {
            return nil
        }

        let profile = TunnelProfile(
            id: id,
            kind: kind,
            localHost: localHost,
            localPort: localPort,
            remoteHost: remoteHost,
            remotePort: remotePort
        )
        return TunnelProfileEditResult(
            profile: profile,
            endpointSessionID: selectedEndpointSessionID()
        )
    }

    @objc private func kindControlChanged(_ sender: NSSegmentedControl) {
        updateKindDependentFields()
    }

    @objc private func localHostFieldChanged(_ sender: NSTextField) {
        updateBindWarning()
    }

    private func configureEndpointPopup(existingRecord: TunnelProfileRecord?) {
        endpointPopup.removeAllItems()
        endpointPopup.isEnabled = !endpointSessions.isEmpty
        endpointPopup.setAccessibilityIdentifier("Stacio.Tunnels.endpointSession")

        endpointPopup.addItem(withTitle: "当前 SSH 会话")
        for endpoint in endpointSessions {
            endpointPopup.addItem(withTitle: endpoint.title)
            endpointPopup.lastItem?.representedObject = endpoint.id
        }

        if let endpointSessionID = existingRecord?.endpointSessionId {
            if let matchingIndex = endpointSessions.firstIndex(where: { $0.id == endpointSessionID }) {
                endpointPopup.selectItem(at: matchingIndex + 1)
            } else {
                // Preserve a missing binding so editing a port cannot silently
                // redirect the tunnel to a different SSH server.
                endpointPopup.addItem(withTitle: "原 SSH 会话已不存在，请重新选择")
                endpointPopup.lastItem?.representedObject = endpointSessionID
                endpointPopup.selectItem(at: endpointPopup.numberOfItems - 1)
                endpointPopup.isEnabled = true
            }
        } else {
            endpointPopup.selectItem(at: 0)
        }
    }

    private func selectedEndpointSessionID() -> String? {
        endpointPopup.selectedItem?.representedObject as? String
    }

    private static func makeFormView(
        endpointPopup: NSPopUpButton,
        idField: NSTextField,
        kindControl: NSSegmentedControl,
        localHostField: NSTextField,
        localPortField: NSTextField,
        remoteHostField: NSTextField,
        remotePortField: NSTextField,
        bindWarningLabel: NSTextField
    ) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 512, height: 282))
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let rows: [(String, NSView)] = [
            ("SSH 会话端点", endpointPopup),
            ("配置标识", idField),
            ("类型", kindControl),
            ("本地主机", localHostField),
            ("本地端口", localPortField),
            ("远端主机", remoteHostField),
            ("远端端口", remotePortField)
        ]

        [
            idField,
            localHostField,
            localPortField,
            remoteHostField,
            remotePortField
        ].forEach { field in
            field.cell?.usesSingleLineMode = true
            field.isEditable = true
            field.isSelectable = true
            StacioDesignSystem.styleTextField(field)
        }
        StacioDesignSystem.stylePopupButton(endpointPopup)
        StacioDesignSystem.styleSegmentedControl(kindControl)
        bindWarningLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        bindWarningLabel.textColor = StacioDesignSystem.theme.dangerColor
        bindWarningLabel.lineBreakMode = .byWordWrapping
        bindWarningLabel.maximumNumberOfLines = 2
        bindWarningLabel.isHidden = true
        bindWarningLabel.translatesAutoresizingMaskIntoConstraints = false

        endpointPopup.setAccessibilityIdentifier("Stacio.Tunnels.endpointSession")
        idField.setAccessibilityIdentifier("Stacio.Tunnels.id")
        kindControl.setAccessibilityIdentifier("Stacio.Tunnels.kind")
        localHostField.setAccessibilityIdentifier("Stacio.Tunnels.localHost")
        localPortField.setAccessibilityIdentifier("Stacio.Tunnels.localPort")
        remoteHostField.setAccessibilityIdentifier("Stacio.Tunnels.remoteHost")
        remotePortField.setAccessibilityIdentifier("Stacio.Tunnels.remotePort")
        bindWarningLabel.setAccessibilityIdentifier("Stacio.Tunnels.bindWarning")

        let grid = NSGridView(views: rows.map { title, control in
            gridViews(label: title, control: control)
        })
        grid.setAccessibilityIdentifier("Stacio.Tunnels.editorGrid")
        grid.rowSpacing = 9
        grid.columnSpacing = 14
        grid.xPlacement = .fill
        grid.yPlacement = .center
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 96
        grid.column(at: 1).xPlacement = .fill
        container.addSubview(grid)
        container.addSubview(bindWarningLabel)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 512),
            container.heightAnchor.constraint(equalToConstant: 282),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            grid.topAnchor.constraint(equalTo: container.topAnchor),
            bindWarningLabel.leadingAnchor.constraint(equalTo: grid.leadingAnchor, constant: 110),
            bindWarningLabel.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            bindWarningLabel.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 8),
            bindWarningLabel.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor)
        ])

        return container
    }

    private static func gridViews(label: String, control: NSView) -> [NSView] {
        let labelView = NSTextField(labelWithString: label)
        labelView.alignment = .right
        labelView.font = .systemFont(ofSize: NSFont.systemFontSize)
        labelView.textColor = StacioDesignSystem.theme.secondaryTextColor
        labelView.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        return [labelView, control]
    }

    private static func segment(for kind: TunnelKind) -> Int {
        switch kind {
        case .local: 0
        case .remote: 1
        case .dynamic: 2
        }
    }

    private func kind(for segment: Int) -> TunnelKind {
        switch segment {
        case 1: .remote
        case 2: .dynamic
        default: .local
        }
    }

    private func updateKindDependentFields() {
        let isDynamic = kind(for: kindControl.selectedSegment) == .dynamic
        remoteHostField.isHidden = isDynamic
        remotePortField.isHidden = isDynamic
        formGrid?.row(at: Self.remoteHostRowIndex).isHidden = isDynamic
        formGrid?.row(at: Self.remotePortRowIndex).isHidden = isDynamic
        // Dynamic SOCKS tunnels also need an SSH/SCP login endpoint; only
        // their forwarding target fields are hidden.
        endpointPopup.isEnabled = endpointPopup.numberOfItems > 1
        updateBindWarning()
    }

    private func updateBindWarning() {
        let isDynamic = kind(for: kindControl.selectedSegment) == .dynamic
        let localHost = localHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        bindWarningLabel.isHidden = !(isDynamic && localHost != "127.0.0.1")
    }

    private static let dynamicPlaceholderRemoteHost = "socks"
    private static let remoteHostRowIndex = 5
    private static let remotePortRowIndex = 6
}

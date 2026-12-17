import AppKit
import StacioCoreBindings

public struct GraphicsSessionDiagnostic: Equatable {
    public let protocolName: String
    public let host: String
    public let port: UInt16
    public let adapterPath: String?
    public let launchArguments: [String]
    public let status: String
    public let presentation: GraphicsRuntimePresentation

    public init(
        protocolName: String,
        host: String,
        port: UInt16,
        adapterPath: String?,
        launchArguments: [String],
        status: String,
        presentation: GraphicsRuntimePresentation = .diagnostic
    ) {
        self.protocolName = protocolName
        self.host = host
        self.port = port
        self.adapterPath = adapterPath
        self.launchArguments = launchArguments
        self.status = status
        self.presentation = presentation
    }
}

private final class GraphicsClipboardSyncOwnership {
    static let shared = GraphicsClipboardSyncOwnership()

    private let lock = NSLock()
    private weak var activeSessionObject: AnyObject?

    func activate(_ session: any EmbeddedGraphicsSessionLifecycle) {
        let sessionObject = session as AnyObject
        lock.lock()
        defer { lock.unlock() }
        guard activeSessionObject !== sessionObject else { return }
        (activeSessionObject as? any EmbeddedGraphicsSessionLifecycle)?
            .setClipboardSynchronizationEnabled(false)
        activeSessionObject = sessionObject
        session.setClipboardSynchronizationEnabled(true)
    }

    func deactivate(_ session: any EmbeddedGraphicsSessionLifecycle) {
        let sessionObject = session as AnyObject
        lock.lock()
        defer { lock.unlock() }
        guard activeSessionObject === sessionObject else { return }
        activeSessionObject = nil
        session.setClipboardSynchronizationEnabled(false)
    }

    func isActive(_ session: any EmbeddedGraphicsSessionLifecycle) -> Bool {
        let sessionObject = session as AnyObject
        lock.lock()
        defer { lock.unlock() }
        return activeSessionObject === sessionObject
    }
}

public final class GraphicsSessionPaneViewController: NSViewController {
    public private(set) var runtimeID: String
    public private(set) var diagnostic: GraphicsSessionDiagnostic
    private var onClose: ((String) -> Void)?
    private var attachment: GraphicsRuntimeAttachment? { didSet { onDesktopToolsChanged?() } }
    private var attachmentGeneration: UInt64 = 1
    private var isConnecting = false { didSet { onDesktopToolsChanged?() } }
    var onDesktopToolsChanged: (() -> Void)?
    var onRDPTool: ((RDPDesktopTool) -> Void)? { didSet { onDesktopToolsChanged?() } }
    var showsDesktopTools: Bool {
        attachment != nil && !didCloseRuntime && !presentsConnectionState && pendingCertificate == nil
            && renderSurfaceView?.hasRenderedImage == true
            && ["RDP", "VNC"].contains(diagnostic.protocolName.uppercased())
    }
    var showsRDPTools: Bool {
        showsDesktopTools && diagnostic.protocolName == "RDP" && onRDPTool != nil
    }
    private var connectionFailureMessage: String?
    private var pendingCertificate: RDPCertificateChallenge?
    private var trustedCertificate: RDPCertificateChallenge?
    private var didCloseRuntime = false
    // A closed tab may still be retained by AppKit during a transition.
    let launchCancellation = Progress(totalUnitCount: 1)
    private var copiedDiagnosticSummary = ""
    private var renderSurfaceView: GraphicsRenderSurfaceView? { didSet { onDesktopToolsChanged?() } }
    private var redirectionEdited = false
    private let frameDeliveryLock = NSLock()
    private var pendingFrameDelivery: (
        frame: GraphicsFrame,
        generation: UInt64,
        surface: GraphicsRenderSurfaceView
    )?
    private var frameDeliveryScheduled = false
    private var observesWindowKeyState = false
    /// 文件拖传回调。外部（WorkspaceViewController）注入以复用 FilesCoordinator 上传到远端 /tmp/。
    /// 为 nil 时提示用户先连接 SSH 会话。
    public var fileUploadHandler: (([String], @escaping (Result<[String], Error>) -> Void) -> Void)?
    private var retryAction: (() -> Void)?
    private let connectionStateView: SessionConnectionStateView

    private let titleLabel = NSTextField(labelWithString: L10n.Graphics.title)
    private let engineLabel: NSTextField
    private let statusIconView = NSImageView()
    private let summaryLabel: NSTextField
    private let endpointValue: NSTextField
    private let adapterValue: NSTextField
    private let statusValue: NSTextField
    private let argumentsValue: NSTextField
    private let copyButton = StacioHoverButton(title: L10n.Graphics.copyDiagnostic, target: nil, action: nil)

    public var visibleTextSnapshotForTesting: String {
        _ = view
        if let pendingCertificate { return pendingCertificate.reason }
        if connectionStateView.isHidden == false, presentsConnectionState {
            return connectionStateView.visibleTextForTesting
        }
        return [
            visibleText(titleLabel),
            visibleText(engineLabel),
            visibleText(summaryLabel),
            visibleText(endpointValue).map { "\(L10n.Graphics.endpointDetail)：\($0)" },
            visibleText(adapterValue).map { "\(L10n.Graphics.adapterPath)：\($0)" },
            visibleText(statusValue).map { "\(L10n.Graphics.runtimeStatus)：\($0)" },
            visibleText(argumentsValue).map { "\(L10n.Graphics.launchArguments)：\($0)" }
        ].compactMap { $0 }.joined(separator: "\n")
    }

    public var copiedDiagnosticSummaryForTesting: String {
        copiedDiagnosticSummary
    }

    public var hasEmbeddedRenderSurfaceForTesting: Bool {
        _ = view
        return renderSurfaceView != nil
    }

    public var isConnectionStateVisibleForTesting: Bool {
        _ = view
        return presentsConnectionState && connectionStateView.isHidden == false
    }

    public var hasExternalClientPresentationForTesting: Bool {
        if case .externalClient = diagnostic.presentation {
            return true
        }
        return false
    }

    public var renderedFrameSizeForTesting: CGSize? {
        _ = view
        return renderSurfaceView?.renderedFrameSizeForTesting
    }

    public var hasRenderedImageForTesting: Bool {
        _ = view
        return renderSurfaceView?.hasRenderedImageForTesting ?? false
    }

    public var renderSurfaceFrameForTesting: NSRect? {
        _ = view
        return renderSurfaceView?.frame
    }

    public var remotePointerPositionForTesting: CGPoint? {
        _ = view
        return renderSurfaceView?.remotePointerPositionForTesting
    }

    public var isRemotePointerVisibleForTesting: Bool {
        _ = view
        return renderSurfaceView?.isRemotePointerVisibleForTesting ?? false
    }

    public var remotePointerBitmapSizeForTesting: CGSize? {
        _ = view
        return renderSurfaceView?.remotePointerBitmapSizeForTesting
    }

    public var remotePointerAnchorPointForTesting: CGPoint? {
        _ = view
        return renderSurfaceView?.remotePointerAnchorPointForTesting
    }

    public var statusToastTextForTesting: String? {
        _ = view
        return renderSurfaceView?.statusToastTextForTesting
    }

    public var isStatusToastVisibleForTesting: Bool {
        _ = view
        return renderSurfaceView?.isStatusToastVisibleForTesting ?? false
    }

    public var hasVisibleDiagnosticChromeForTesting: Bool {
        _ = view
        return [
            titleLabel,
            engineLabel,
            statusIconView,
            summaryLabel,
            endpointValue,
            adapterValue,
            statusValue,
            argumentsValue,
            copyButton
        ].contains { isEffectivelyVisible($0) }
    }

    public init(
        runtimeID: String,
        title: String,
        diagnostic: GraphicsSessionDiagnostic,
        attachment: GraphicsRuntimeAttachment? = nil,
        onClose: ((String) -> Void)? = nil
    ) {
        self.runtimeID = runtimeID
        self.diagnostic = diagnostic
        self.attachment = attachment
        self.isConnecting = Self.isAwaitingInitialFrame(in: attachment)
        self.onClose = onClose
        self.connectionStateView = SessionConnectionStateView(
            protocolName: diagnostic.protocolName,
            endpoint: "\(diagnostic.host):\(diagnostic.port)"
        )
        self.engineLabel = NSTextField(labelWithString: Self.engineText(for: diagnostic))
        self.summaryLabel = NSTextField(labelWithString: Self.summaryText(for: diagnostic))
        self.endpointValue = NSTextField(labelWithString: "\(diagnostic.host):\(diagnostic.port)")
        self.adapterValue = NSTextField(labelWithString: diagnostic.adapterPath ?? L10n.Graphics.missingAdapter)
        self.statusValue = NSTextField(labelWithString: diagnostic.status)
        self.argumentsValue = NSTextField(
            labelWithString: diagnostic.launchArguments.isEmpty ? "-" : diagnostic.launchArguments.joined(separator: " ")
        )
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    deinit {
        launchCancellation.cancel()
        NotificationCenter.default.removeObserver(self)
        deactivateClipboardSynchronization()
    }

    public init(
        connectingRuntimeID runtimeID: String,
        title: String,
        protocolName: String,
        host: String,
        port: UInt16
    ) {
        let diagnostic = GraphicsSessionDiagnostic(
            protocolName: protocolName,
            host: host,
            port: port,
            adapterPath: nil,
            launchArguments: [],
            status: L10n.TerminalLifecycle.connecting
        )
        self.runtimeID = runtimeID
        self.diagnostic = diagnostic
        self.attachment = nil
        self.onClose = nil
        self.isConnecting = true
        self.connectionStateView = SessionConnectionStateView(
            protocolName: protocolName,
            endpoint: "\(host):\(port)"
        )
        self.engineLabel = NSTextField(labelWithString: Self.engineText(for: diagnostic))
        self.summaryLabel = NSTextField(labelWithString: Self.summaryText(for: diagnostic))
        self.endpointValue = NSTextField(labelWithString: "\(host):\(port)")
        self.adapterValue = NSTextField(labelWithString: L10n.Graphics.missingAdapter)
        self.statusValue = NSTextField(labelWithString: L10n.TerminalLifecycle.connecting)
        self.argumentsValue = NSTextField(labelWithString: "-")
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    public func closeGraphicsRuntime() {
        guard !didCloseRuntime else { return }
        didCloseRuntime = true
        trustedCertificate = nil
        onRDPTool = nil
        launchCancellation.cancel()
        let closingRuntimeID = runtimeID
        advanceAttachmentGeneration()
        attachment = nil
        setRetryAction(nil)
        onClose?(closingRuntimeID)
        onClose = nil
    }

    public func setRetryAction(_ action: (() -> Void)?) {
        retryAction = action
        connectionStateView.setRetryAction(
            title: L10n.TerminalLifecycle.reconnect,
            action: action == nil ? nil : { [weak self] in
                self?.retryFromConnectionState()
            }
        )
    }

    func certificatePin(host: String, port: UInt16) -> Data? {
        guard let trustedCertificate, !didCloseRuntime,
              trustedCertificate.host == host, trustedCertificate.port == port else { return nil }
        return trustedCertificate.sha256
    }

    @discardableResult
    public func attachRuntime(
        runtimeID: String,
        diagnostic: GraphicsSessionDiagnostic,
        attachment: GraphicsRuntimeAttachment?,
        onClose: ((String) -> Void)?
    ) -> Bool {
        guard didCloseRuntime == false else {
            onClose?(runtimeID)
            return false
        }
        self.runtimeID = runtimeID
        self.diagnostic = diagnostic
        advanceAttachmentGeneration()
        self.attachment = attachment
        redirectionEdited = false
        self.onClose = onClose
        connectionFailureMessage = nil
        isConnecting = Self.isAwaitingInitialFrame(in: attachment)
        refreshDiagnosticLabels()
        if isViewLoaded {
            rebuildPresentation(animated: view.window != nil)
        }
        return true
    }

    public func displayConnectionFailure(_ diagnostic: GraphicsSessionDiagnostic) {
        guard didCloseRuntime == false else { return }
        self.diagnostic = diagnostic
        advanceAttachmentGeneration()
        attachment = nil
        onClose = nil
        isConnecting = false
        let message = RuntimeDiagnosticFormatter.userMessage(diagnostic.status)
        connectionFailureMessage = message.hasPrefix(L10n.TerminalLifecycle.connectionFailed)
            ? message
            : L10n.TerminalLifecycle.connectionFailedMessage(message)
        connectionStateView.update(
            phase: .failed(message: connectionFailureMessage ?? L10n.TerminalLifecycle.connectionFailed),
            protocolName: diagnostic.protocolName,
            endpoint: "\(diagnostic.host):\(diagnostic.port)"
        )
        refreshDiagnosticLabels()
        if isViewLoaded {
            rebuildPresentation(animated: view.window != nil)
        }
    }

    public func copyDiagnosticSummary() {
        let summary = diagnosticSummary()
        copiedDiagnosticSummary = summary
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
    }

    public func simulateEmbeddedGraphicsInputForTesting(_ event: GraphicsInputEvent) {
        _ = view
        renderSurfaceView?.sendInputForTesting(event)
    }

    public func simulateEmbeddedFileDropForTesting(paths: [String], at point: NSPoint) {
        _ = view
        renderSurfaceView?.simulateFileDropForTesting(paths: paths, at: point)
    }

    public func simulateRegisteredFileDropForTesting(paths: [String], at point: NSPoint) {
        _ = view
        renderSurfaceView?.simulateRegisteredFileDropForTesting(paths: paths, at: point)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        nil
    }

    public override func loadView() {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        StacioDesignSystem.applyWorkspaceSurface(container)
        view = container
        installCurrentPresentation(in: container)
        observeWindowKeyStateIfNeeded()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        updateClipboardSynchronizationForWindowState()
    }

    public override func viewDidDisappear() {
        exitDesktopFullScreen()
        renderSurfaceView?.releaseActiveInputForFocusLoss()
        deactivateClipboardSynchronization()
        super.viewDidDisappear()
    }

    func enterDesktopFullScreen() {
        guard showsDesktopTools, let surface = renderSurfaceView,
              let window = view.window, window.attachedSheet == nil, surface.window === window,
              isPaneVisibleInWindow, let screen = window.screen else { return }
        surface.presentDesktopFullScreen(on: screen) { [weak self] in
            self?.updateClipboardSynchronizationForWindowState()
        }
        updateClipboardSynchronizationForWindowState()
    }

    func exitDesktopFullScreen() {
        renderSurfaceView?.dismissDesktopFullScreen()
    }

    private func installCurrentPresentation(in container: NSView) {
        renderSurfaceView = nil
        if let challenge = pendingCertificate {
            let generation = attachmentGeneration
            let review = RDPCertificateTrustView(challenge: challenge) { [weak self] approved in
                guard let self, !self.didCloseRuntime, self.attachmentGeneration == generation,
                      self.pendingCertificate == challenge else { return }
                self.pendingCertificate = nil
                if approved {
                    self.trustedCertificate = challenge
                    self.retryFromConnectionState()
                } else {
                    self.connectionFailureMessage = "已取消连接，未信任此证书。"
                    self.rebuildPresentation(animated: self.view.window != nil)
                }
            }
            container.addSubview(review)
            NSLayoutConstraint.activate([
                review.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                review.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                review.topAnchor.constraint(equalTo: container.topAnchor),
                review.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            return
        }
        if connectionFailureMessage != nil || (attachment == nil && isConnecting) {
            installConnectionState(in: container)
            return
        }

        if let attachment {
            let surface = makeRenderSurface(
                for: attachment,
                generation: attachmentGeneration
            )
            // AppKit moves just this view into its full-screen window. A flexible
            // frame continues to follow the pane when AppKit puts the view back.
            surface.autoresizingMask = [.width, .height]
            surface.frame = container.bounds
            container.addSubview(surface)
            renderSurfaceView = surface
            // The first frame can arrive after attachment but before the view loads.
            // A static desktop may never send another frame to dismiss the overlay.
            if isConnecting && surface.hasRenderedImage {
                isConnecting = false
            }
            if let client = activeRDPClient { reportRestoredDevices(client) }
            if isConnecting {
                installConnectionState(in: container)
            }
            return
        }

        if presentsConnectionState {
            installConnectionState(in: container)
            return
        }

        if case .externalClient = diagnostic.presentation {
            configureExternalClientLayout(in: container)
            return
        }

        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        engineLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        engineLabel.textColor = .secondaryLabelColor
        engineLabel.translatesAutoresizingMaskIntoConstraints = false

        statusIconView.image = Self.statusImage(for: diagnostic)
        statusIconView.contentTintColor = Self.statusColor(for: diagnostic)
        statusIconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .semibold)
        statusIconView.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        summaryLabel.textColor = StacioDesignSystem.theme.primaryTextColor
        summaryLabel.maximumNumberOfLines = 2
        summaryLabel.lineBreakMode = .byWordWrapping
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        copyButton.target = self
        copyButton.action = #selector(copyDiagnosticButtonPressed)
        copyButton.bezelStyle = .rounded
        copyButton.setAccessibilityIdentifier("Stacio.Graphics.copyDiagnostic")
        copyButton.setAccessibilityLabel(L10n.Graphics.copyDiagnostic)
        copyButton.translatesAutoresizingMaskIntoConstraints = false
        StacioDesignSystem.stylePrimaryButton(copyButton)

        let summaryHeader = NSStackView(views: [statusIconView, summaryLabel])
        summaryHeader.orientation = .horizontal
        summaryHeader.alignment = .centerY
        summaryHeader.spacing = 10
        summaryHeader.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        for row in [
            makeRow(label: L10n.Graphics.endpointDetail, value: endpointValue),
            makeRow(label: L10n.Graphics.runtimeStatus, value: statusValue),
            makeRow(label: L10n.Graphics.adapterPath, value: adapterValue),
            makeRow(label: L10n.Graphics.launchArguments, value: argumentsValue)
        ] {
            stack.addArrangedSubview(row)
        }

        container.addSubview(titleLabel)
        container.addSubview(engineLabel)
        container.addSubview(summaryHeader)
        container.addSubview(stack)
        container.addSubview(copyButton)

        var constraints = [
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 24),

            engineLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            engineLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),

            summaryHeader.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            diagnosticTrailingInset(summaryHeader, in: container, inset: 24),
            summaryHeader.topAnchor.constraint(equalTo: engineLabel.bottomAnchor, constant: 22),
            statusIconView.widthAnchor.constraint(equalToConstant: 28),
            statusIconView.heightAnchor.constraint(equalToConstant: 28),

            stack.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            diagnosticTrailingInset(stack, in: container, inset: 24),

            copyButton.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            copyButton.widthAnchor.constraint(equalToConstant: 96),
            copyButton.heightAnchor.constraint(equalToConstant: 30)
        ]

        constraints.append(contentsOf: [
            stack.topAnchor.constraint(equalTo: summaryHeader.bottomAnchor, constant: 18),
            copyButton.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 20)
        ])

        NSLayoutConstraint.activate(constraints)

    }

    private func installConnectionState(in container: NSView) {
        if let connectionFailureMessage {
            connectionStateView.update(phase: .failed(message: connectionFailureMessage))
        } else {
            connectionStateView.update(phase: .connecting)
        }
        container.addSubview(connectionStateView)
        NSLayoutConstraint.activate([
            connectionStateView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            connectionStateView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            connectionStateView.topAnchor.constraint(equalTo: container.topAnchor),
            connectionStateView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        connectionStateView.setPresented(true, animated: false)
    }

    private func rebuildPresentation(animated: Bool) {
        let container = view
        connectionStateView.setPresented(false, animated: false)
        container.subviews.forEach { $0.removeFromSuperview() }
        installCurrentPresentation(in: container)
        guard animated,
              NSWorkspace.shared.accessibilityDisplayShouldReduceMotion == false
        else {
            container.alphaValue = 1
            return
        }
        StacioDesignSystem.fadeIn(container)
    }

    private func refreshDiagnosticLabels() {
        engineLabel.stringValue = Self.engineText(for: diagnostic)
        summaryLabel.stringValue = Self.summaryText(for: diagnostic)
        endpointValue.stringValue = "\(diagnostic.host):\(diagnostic.port)"
        adapterValue.stringValue = diagnostic.adapterPath ?? L10n.Graphics.missingAdapter
        statusValue.stringValue = diagnostic.status
        argumentsValue.stringValue = diagnostic.launchArguments.isEmpty
            ? "-"
            : diagnostic.launchArguments.joined(separator: " ")
    }

    private var presentsConnectionState: Bool {
        isConnecting || connectionFailureMessage != nil
    }

    private static func isAwaitingInitialFrame(
        in attachment: GraphicsRuntimeAttachment?
    ) -> Bool {
        guard let lifecycle = attachment?.session as? any EmbeddedGraphicsSessionLifecycle,
              lifecycle.latestFrame == nil else {
            return false
        }
        // VNC can finish its handshake before sending any pixels.
        switch lifecycle.lifecycleState {
        case .connecting, .connected:
            return true
        case .disconnected:
            return false
        }
    }

    private func retryFromConnectionState() {
        guard didCloseRuntime == false,
              connectionFailureMessage != nil,
              let retryAction
        else { return }

        showReconnectingState()
        retryAction()
    }

    var activeRDPClient: EmbeddedRDPGraphicsSession? {
        guard showsRDPTools else { return nil }
        return attachment?.session as? EmbeddedRDPGraphicsSession
    }

    /// A restored share can be rejected independently of the desktop login.
    /// Stop watching as soon as the user applies a new selection on this tab.
    private func reportRestoredDevices(_ client: EmbeddedRDPGraphicsSession, attempts: Int = 22) {
        guard client.hasInitialRedirection, !redirectionEdited else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak client] in
            guard let self, let client, self.activeRDPClient === client, !self.redirectionEdited else { return }
            let pending = client.initialRedirectionIssues()
            if attempts > 1 && pending.contains(where: { $0 == .Pending || $0 == .UsbUnavailable || $0 == .DriveUnavailable }) {
                self.reportRestoredDevices(client, attempts: attempts - 1)
                return
            }
            if !pending.isEmpty {
                let messages = pending.map { RDPDesktopOptionsViewController.message(for: $0 == .Pending ? RdpRedirectError.Timeout : $0) }
                self.showRDPStatus(messages.joined(separator: " "), duration: 8)
            }
        }
    }

    func showRDPStatus(_ message: String, duration: TimeInterval = 5) {
        redirectionEdited = true
        renderSurfaceView?.showStatusToast(message, duration: duration)
    }

    func prepareRDPReconfiguration() -> Bool {
        guard showsRDPTools else { return false }
        let stop = onClose
        let previous = runtimeID
        showReconnectingState()
        stop?(previous)
        return true
    }

    private func showReconnectingState() {
        connectionFailureMessage = nil
        advanceAttachmentGeneration()
        attachment = nil
        onClose = nil
        isConnecting = true
        diagnostic = GraphicsSessionDiagnostic(
            protocolName: diagnostic.protocolName,
            host: diagnostic.host,
            port: diagnostic.port,
            adapterPath: diagnostic.adapterPath,
            launchArguments: diagnostic.launchArguments,
            status: L10n.TerminalLifecycle.connecting,
            presentation: diagnostic.presentation
        )
        connectionStateView.update(
            phase: .connecting,
            protocolName: diagnostic.protocolName,
            endpoint: "\(diagnostic.host):\(diagnostic.port)"
        )
        refreshDiagnosticLabels()
        if isViewLoaded {
            rebuildPresentation(animated: view.window != nil)
        }
    }

    private func diagnosticTrailingInset(_ row: NSView, in container: NSView, inset: CGFloat) -> NSLayoutConstraint {
        // A tab can have a zero-width frame while AppKit attaches its split pane.
        let constraint = row.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -inset)
        constraint.priority = NSLayoutConstraint.Priority(999)
        return constraint
    }

    private func configureExternalClientLayout(in container: NSView) {
        titleLabel.stringValue = title ?? L10n.Graphics.title
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        engineLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        engineLabel.textColor = .secondaryLabelColor
        engineLabel.translatesAutoresizingMaskIntoConstraints = false

        statusIconView.image = NSImage(systemSymbolName: "display.and.arrow.down", accessibilityDescription: L10n.Graphics.status)
        statusIconView.contentTintColor = StacioDesignSystem.theme.accentColor
        statusIconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        statusIconView.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = .systemFont(ofSize: 15, weight: .medium)
        summaryLabel.textColor = StacioDesignSystem.theme.primaryTextColor
        summaryLabel.maximumNumberOfLines = 3
        summaryLabel.lineBreakMode = .byWordWrapping
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, engineLabel, summaryLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 6
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView(views: [statusIconView, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 28),
            diagnosticTrailingInset(row, in: container, inset: 28),
            row.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            statusIconView.widthAnchor.constraint(equalToConstant: 32),
            statusIconView.heightAnchor.constraint(equalToConstant: 32),
            summaryLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 560)
        ])
    }

    private func makeRenderSurface(
        for attachment: GraphicsRuntimeAttachment,
        generation: UInt64
    ) -> GraphicsRenderSurfaceView {
        let surface = GraphicsRenderSurfaceView(frame: .zero)
        surface.preserveInitialDesktopSize = attachment.session is EmbeddedRDPGraphicsSession
        surface.onDisplayRefreshRateChanged = { [weak self, weak session = attachment.session] fps in
            guard self?.isCurrentAttachment(generation: generation) == true else { return }
            session?.setDisplayRefreshRate(fps)
        }
        surface.inputHandler = { [weak self, weak session = attachment.session] event in
            guard self?.isCurrentAttachment(generation: generation) == true else { return }
            if Self.inputClaimsClipboardSynchronization(event),
               let lifecycle = session as? any EmbeddedGraphicsSessionLifecycle {
                GraphicsClipboardSyncOwnership.shared.activate(lifecycle)
            }
            session?.sendInput(event)
        }
        attachment.session.onFrame = { [weak self, weak surface] frame in
            guard let surface else { return }
            self?.enqueueLatestFrame(frame, generation: generation, surface: surface)
        }
        if let source = attachment.session as? DesktopFrameSource {
            source.setDisplayUpdateHandler { [weak self, weak source, weak surface] in
                DispatchQueue.main.async { [weak self, weak source, weak surface] in
                    guard self?.isCurrentAttachment(generation: generation) == true,
                          let surface, self?.renderSurfaceView === surface else { return }
                    surface.requestPresentation { [weak self, weak source, weak surface] in
                        guard self?.isCurrentAttachment(generation: generation) == true,
                              self?.renderSurfaceView === surface else { return nil }
                        return source?.takeDisplayFrame()
                    }
                }
            }
        }
        if let latestFrame = (attachment.session as? EmbeddedGraphicsSessionLifecycle)?.latestFrame {
            // A cached frame is part of the initial view state. Render it
            // before returning from view construction so reconnects do not
            // briefly show a blank surface while waiting for another frame.
            let renderInitialFrame = { [weak self, weak surface] in
                guard let self,
                      let surface,
                      self.isCurrentAttachment(generation: generation) else { return }
                surface.display(latestFrame)
            }
            if Thread.isMainThread {
                renderInitialFrame()
            } else {
                DispatchQueue.main.sync(execute: renderInitialFrame)
            }
        }
        attachment.session.onPointerPosition = { [weak self, weak surface] x, y in
            if Thread.isMainThread {
                guard self?.isCurrentAttachment(generation: generation) == true else { return }
                surface?.updateRemotePointerPosition(x: x, y: y)
            } else {
                DispatchQueue.main.async { [weak self, weak surface] in
                    guard self?.isCurrentAttachment(generation: generation) == true else { return }
                    surface?.updateRemotePointerPosition(x: x, y: y)
                }
            }
        }
        attachment.session.onPointerVisibilityChanged = { [weak self, weak surface] isVisible in
            if Thread.isMainThread {
                guard self?.isCurrentAttachment(generation: generation) == true else { return }
                surface?.setRemotePointerVisible(isVisible)
            } else {
                DispatchQueue.main.async { [weak self, weak surface] in
                    guard self?.isCurrentAttachment(generation: generation) == true else { return }
                    surface?.setRemotePointerVisible(isVisible)
                }
            }
        }
        attachment.session.onPointerBitmap = { [weak self, weak surface] bitmap in
            if Thread.isMainThread {
                guard self?.isCurrentAttachment(generation: generation) == true else { return }
                surface?.setRemotePointerBitmap(bitmap)
            } else {
                DispatchQueue.main.async { [weak self, weak surface] in
                    guard self?.isCurrentAttachment(generation: generation) == true else { return }
                    surface?.setRemotePointerBitmap(bitmap)
                }
            }
        }
        // VNC/RDP lifecycle 回调
        if let lifecycle = attachment.session as? EmbeddedGraphicsSessionLifecycle {
            let connectedHandler: (Int, Int, String) -> Void = { [weak self] width, height, name in
                DispatchQueue.main.async {
                    guard self?.isCurrentAttachment(generation: generation) == true else { return }
                    self?.handleVNCGraphicsConnected(width: width, height: height, name: name)
                }
            }
            let disconnectedHandler: (String) -> Void = { [weak self] reason in
                DispatchQueue.main.async {
                    guard self?.isCurrentAttachment(generation: generation) == true else { return }
                    self?.handleVNCGraphicsDisconnected(
                        reason: reason,
                        generation: generation
                    )
                }
            }
            lifecycle.onConnected = connectedHandler
            lifecycle.onDisconnected = disconnectedHandler
            lifecycle.onClipboard = { [weak self, weak lifecycle] text in
                let updatePasteboard = { [weak self, weak lifecycle] in
                    guard self?.isCurrentAttachment(generation: generation) == true,
                          let lifecycle,
                          GraphicsClipboardSyncOwnership.shared.isActive(lifecycle) else { return }
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                }
                if Thread.isMainThread {
                    updatePasteboard()
                } else {
                    DispatchQueue.main.async(execute: updatePasteboard)
                }
            }
            lifecycle.onError = { [weak self] message in
                DispatchQueue.main.async {
                    guard self?.isCurrentAttachment(generation: generation) == true else { return }
                    self?.renderSurfaceView?.showStatusToast("远程桌面错误：\(message)", duration: 5.0)
                }
            }
            if let latestError = lifecycle.latestError {
                lifecycle.onError?(latestError)
            }
            switch lifecycle.lifecycleState {
            case .connecting:
                break
            case let .connected(width, height, name):
                connectedHandler(width, height, name)
            case let .disconnected(reason):
                disconnectedHandler(reason)
            }
        }
        if diagnostic.protocolName.lowercased() == "rdp" {
            surface.onFileDrop = { [weak self, weak surface] paths in
                guard let self, let surface, self.isCurrentAttachment(generation: generation) else { return }
                surface.window?.makeKey()
                surface.window?.makeFirstResponder(surface)
                self.pasteRDPFiles(paths, surface: surface, generation: generation, fromClipboard: false)
            }
            surface.onPasteFiles = { [weak self, weak surface] paths in
                guard let self, let surface, self.isCurrentAttachment(generation: generation) else { return }
                self.pasteRDPFiles(paths, surface: surface, generation: generation, fromClipboard: true)
            }
            return surface
        }
        surface.onFileDrop = { [weak self] paths in
            guard self?.isCurrentAttachment(generation: generation) == true else { return }
            self?.handleFileDrop(paths: paths, generation: generation)
        }
        return surface
    }

    private func pasteRDPFiles(_ paths: [String], surface: GraphicsRenderSurfaceView, generation: UInt64, fromClipboard: Bool) {
        guard let session = attachment?.session as? EmbeddedRDPGraphicsSession, !isConnecting else {
            surface.showStatusToast("当前远程桌面暂时无法粘贴文件。", duration: 4)
            return
        }
        let ticket = surface.beginFilePaste()
        let pasteboard = fromClipboard ? surface.filePasteboardProvider() : nil
        let changeCount = pasteboard?.changeCount
        session.pasteFiles(paths, isCurrent: { [weak self, weak surface] in
            guard let self, let surface, self.isCurrentAttachment(generation: generation),
                  self.renderSurfaceView === surface, self.isPaneVisibleInWindow,
                  surface.window?.firstResponder === surface,
                  surface.pasteGeneration == ticket, pasteboard?.changeCount == changeCount else { return false }
            return true
        }, onError: { [weak surface] message in
            surface?.showStatusToast(message, duration: 5)
        })
    }

    private func handleFileDrop(paths: [String], generation: UInt64) {
        guard let handler = fileUploadHandler else {
            renderSurfaceView?.showStatusToast("请先连接同一主机的 SSH 会话以使用文件传输", duration: 4.0)
            return
        }
        let count = paths.count
        renderSurfaceView?.showStatusToast("正在上传 \(count) 个文件到远端 /tmp/...", duration: 60.0)
        handler(paths) { [weak self] result in
            DispatchQueue.main.async {
                guard self?.isCurrentAttachment(generation: generation) == true else { return }
                switch result {
                case .success(let uploadedRemotePaths):
                    let message = uploadedRemotePaths.isEmpty
                        ? "已上传到远端 /tmp/"
                        : "已上传到远端 \(uploadedRemotePaths.joined(separator: ", "))"
                    self?.renderSurfaceView?.showStatusToast(message, duration: 3.0)
                case .failure(let error):
                    self?.renderSurfaceView?.showStatusToast("上传失败：\(error.localizedDescription)", duration: 5.0)
                }
            }
        }
    }

    private func handleVNCGraphicsConnected(width: Int, height: Int, name: String) {
        // 连接成功——确保渲染层已安装
        if renderSurfaceView == nil {
            rebuildPresentation(animated: view.window != nil)
        }
    }

    private func handleVNCGraphicsDisconnected(reason: String, generation: UInt64) {
        guard isCurrentAttachment(generation: generation) else { return }
        let challenge = (attachment?.session as? EmbeddedRDPGraphicsSession)?.certificateChallenge
        // 断线时恢复诊断面板
        let message = RuntimeDiagnosticFormatter.userMessage(reason)
        connectionFailureMessage = message.hasPrefix(L10n.TerminalLifecycle.connectionFailed)
            ? message
            : L10n.TerminalLifecycle.connectionFailedMessage(message)
        advanceAttachmentGeneration()
        if let challenge, retryAction != nil, diagnostic.protocolName == "RDP",
           diagnostic.host == challenge.host, diagnostic.port == challenge.port {
            pendingCertificate = challenge
        }
        attachment = nil
        let stop = onClose
        onClose = nil
        stop?(runtimeID)
        refreshDiagnosticLabels()
        if isViewLoaded {
            rebuildPresentation(animated: view.window != nil)
        }
    }

    private func enqueueLatestFrame(
        _ frame: GraphicsFrame,
        generation: UInt64,
        surface: GraphicsRenderSurfaceView
    ) {
        frameDeliveryLock.lock()
        // A retired connection can still finish decoding after a reconnect.
        // It must not displace the new connection's only pending picture.
        guard attachmentGeneration == generation else {
            frameDeliveryLock.unlock()
            return
        }
        pendingFrameDelivery = (frame, generation, surface)
        let shouldSchedule = frameDeliveryScheduled == false
        if shouldSchedule {
            frameDeliveryScheduled = true
        }
        frameDeliveryLock.unlock()

        // A callback produced on the main thread is already serialized with
        // AppKit rendering. Deliver it immediately so a first frame is not
        // left waiting behind another run-loop turn. Frames produced by the
        // graphics worker remain coalesced onto the main queue.
        if Thread.isMainThread {
            deliverLatestFrame()
        } else if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.deliverLatestFrame()
            }
        }
    }

    private func deliverLatestFrame() {
        frameDeliveryLock.lock()
        let delivery = pendingFrameDelivery
        pendingFrameDelivery = nil
        frameDeliveryScheduled = false
        frameDeliveryLock.unlock()

        guard let delivery,
              isCurrentAttachment(generation: delivery.generation),
              renderSurfaceView === delivery.surface else { return }
        let firstFrame = !delivery.surface.hasRenderedImage
        guard delivery.surface.submit(delivery.frame) else { return }
        if firstFrame && !isConnecting { onDesktopToolsChanged?() }
        if isConnecting {
            isConnecting = false
            connectionFailureMessage = nil
            connectionStateView.setPresented(false, animated: view.window != nil)
            if let client = activeRDPClient { reportRestoredDevices(client) }
            updateClipboardSynchronizationForWindowState()
        }
    }

    private func advanceAttachmentGeneration() {
        exitDesktopFullScreen()
        pendingCertificate = nil
        deactivateClipboardSynchronization()
        frameDeliveryLock.lock()
        pendingFrameDelivery = nil
        defer { frameDeliveryLock.unlock() }
        attachmentGeneration &+= 1
        if attachmentGeneration == 0 {
            attachmentGeneration = 1
        }
    }

    private static func inputClaimsClipboardSynchronization(_ event: GraphicsInputEvent) -> Bool {
        switch event {
        case .mouseButton, .scroll, .key, .unicodeText, .fileDrop, .clipboardTextPaste:
            return true
        case .resize, .mouseMoved, .quality, .close:
            return false
        }
    }

    private func observeWindowKeyStateIfNeeded() {
        guard observesWindowKeyState == false else { return }
        observesWindowKeyState = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(graphicsWindowKeyStateChanged(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(graphicsWindowKeyStateChanged(_:)),
            name: NSWindow.didResignKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(graphicsWindowKeyStateChanged(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    @objc private func graphicsWindowKeyStateChanged(_ notification: Notification) {
        if let window = notification.object as? NSWindow,
           window !== renderSurfaceView?.window { return }
        if notification.name == NSWindow.didResignKeyNotification
            || notification.name == NSApplication.didResignActiveNotification {
            renderSurfaceView?.releaseActiveInputForFocusLoss()
        }
        updateClipboardSynchronizationForWindowState()
    }

    private func updateClipboardSynchronizationForWindowState() {
        guard renderSurfaceView?.window?.isKeyWindow == true,
              isPaneVisibleInWindow,
              presentsConnectionState == false,
              let lifecycle = attachment?.session as? any EmbeddedGraphicsSessionLifecycle else {
            deactivateClipboardSynchronization()
            return
        }
        GraphicsClipboardSyncOwnership.shared.activate(lifecycle)
    }

    private var isPaneVisibleInWindow: Bool {
        guard let surface = renderSurfaceView, surface.window != nil else { return false }
        var candidate: NSView? = surface
        while let current = candidate {
            if current.isHidden { return false }
            candidate = current.superview
        }
        return true
    }

    private func deactivateClipboardSynchronization() {
        guard let lifecycle = attachment?.session as? any EmbeddedGraphicsSessionLifecycle else { return }
        GraphicsClipboardSyncOwnership.shared.deactivate(lifecycle)
    }

    private func isCurrentAttachment(generation: UInt64) -> Bool {
        didCloseRuntime == false
            && attachment != nil
            && attachmentGeneration == generation
    }

    private func makeRow(label: String, value: NSTextField) -> NSView {
        let title = NSTextField(labelWithString: label)
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        title.textColor = .secondaryLabelColor
        title.translatesAutoresizingMaskIntoConstraints = false

        value.font = .systemFont(ofSize: NSFont.systemFontSize)
        value.lineBreakMode = .byTruncatingMiddle
        value.maximumNumberOfLines = 1
        value.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView(views: [title, value])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            title.widthAnchor.constraint(equalToConstant: 82),
            title.heightAnchor.constraint(equalToConstant: 22),
            value.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            value.heightAnchor.constraint(equalToConstant: 22)
        ])

        return row
    }

    @objc private func copyDiagnosticButtonPressed() {
        copyDiagnosticSummary()
    }

    private func diagnosticSummary() -> String {
        [
            "\(L10n.Graphics.title)：\(diagnostic.protocolName)",
            "\(L10n.Graphics.endpointDetail)：\(diagnostic.host):\(diagnostic.port)",
            "\(L10n.Graphics.runtimeStatus)：\(diagnostic.status)",
            "\(L10n.Graphics.adapterPath)：\(diagnostic.adapterPath ?? L10n.Graphics.missingAdapter)",
            "\(L10n.Graphics.launchArguments)：\(argumentsValue.stringValue)"
        ].joined(separator: "\n")
    }

    private func visibleText(_ textField: NSTextField) -> String? {
        guard isEffectivelyVisible(textField) else { return nil }
        return textField.stringValue
    }

    private func isEffectivelyVisible(_ candidate: NSView) -> Bool {
        var current: NSView? = candidate
        while let view = current {
            if view.isHidden {
                return false
            }
            if view === self.view {
                return true
            }
            current = view.superview
        }
        return false
    }

    private static func summaryText(for diagnostic: GraphicsSessionDiagnostic) -> String {
        if case .externalClient = diagnostic.presentation {
            return diagnostic.status
        }
        if diagnostic.adapterPath == nil || diagnostic.status.contains("缺少") || diagnostic.status.contains("失败") {
            return "\(L10n.Graphics.missingAdapterSummary)：\(diagnostic.status)"
        }
        if diagnostic.status.contains("正在建立") || diagnostic.status.contains("已启动") || diagnostic.status.contains("已打开") {
            return "\(L10n.Graphics.runningSummary)：\(diagnostic.status)"
        }
        return "\(L10n.Graphics.diagnosticSummary)：\(diagnostic.status)"
    }

    private static func engineText(for diagnostic: GraphicsSessionDiagnostic) -> String {
        if case .externalClient(let clientName) = diagnostic.presentation {
            return L10n.Graphics.externalClientEngine(clientName)
        }
        return L10n.Graphics.engine(diagnostic.protocolName)
    }

    private static func statusImage(for diagnostic: GraphicsSessionDiagnostic) -> NSImage? {
        if diagnostic.adapterPath == nil || diagnostic.status.contains("缺少") || diagnostic.status.contains("无效") || diagnostic.status.contains("失败") {
            return NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L10n.Graphics.status)
        }
        if diagnostic.status.contains("正在建立") || diagnostic.status.contains("已启动") || diagnostic.status.contains("已打开") {
            return NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: L10n.Graphics.status)
        }
        return NSImage(systemSymbolName: "info.circle.fill", accessibilityDescription: L10n.Graphics.status)
    }

    private static func statusColor(for diagnostic: GraphicsSessionDiagnostic) -> NSColor {
        if diagnostic.adapterPath == nil || diagnostic.status.contains("缺少") || diagnostic.status.contains("无效") || diagnostic.status.contains("失败") {
            return StacioDesignSystem.theme.warningColor
        }
        if diagnostic.status.contains("正在建立") || diagnostic.status.contains("已启动") || diagnostic.status.contains("已打开") {
            return StacioDesignSystem.theme.accentColor
        }
        return StacioDesignSystem.theme.secondaryTextColor
    }
}

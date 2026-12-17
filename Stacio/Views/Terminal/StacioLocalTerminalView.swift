import AppKit
import SwiftTerm

public final class StacioLocalTerminalView: LocalProcessTerminalView {
    public var onOutput: (([UInt8]) -> Void)?
    public var onUserInput: (([UInt8]) -> Bool)?
    public var onSearchViewportChanged: (() -> Void)?
    public var fontZoomSettingsStore: AppSettingsStore = .shared
    public var contextMenuProvider: ((String?) -> NSMenu?)?
    public var acceptsLocalFileDrops: (() -> Bool)? {
        didSet {
            LocalFileDropHandler.register(self)
        }
    }

    public var localFileDropHandler: (([String]) -> Void)? {
        didSet {
            LocalFileDropHandler.register(self)
        }
    }
    private let semanticOutputProcessor = TerminalSemanticOutputProcessor(
        label: "cn.stacio.terminal.semantic.local.\(UUID().uuidString)"
    )
    private let promptPresentation = TerminalPromptPresentation()
    private var processingOutput = false
    private var pendingScrollPosition: Int?
    private var controlScrollZoomMonitor: Any?
    private var linkInteractionMonitor: Any?
    private var selectionAutoCopyGate = TerminalSelectionAutoCopyGate()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TerminalPromptPresentation.installRedrawHandler(in: getTerminal())
        configureStacioLinkInteraction()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        nil
    }

    deinit {
        semanticOutputProcessor.cancel()
        if let controlScrollZoomMonitor {
            NSEvent.removeMonitor(controlScrollZoomMonitor)
        }
        if let linkInteractionMonitor {
            NSEvent.removeMonitor(linkInteractionMonitor)
        }
    }

    public override var mouseDownCanMoveWindow: Bool {
        false
    }

    public override func dataReceived(slice: ArraySlice<UInt8>) {
        let bytes = Array(slice)
        onOutput?(bytes)
        let settings = fontZoomSettingsStore.snapshot()
        let configuration = TerminalSemanticHighlightConfiguration(
            level: settings.terminalHighlightLevel,
            richHighlightingEnabled: settings.terminalRichHighlightingEnabled,
            theme: TerminalAppearanceApplier.highlightTheme(for: settings, appearance: effectiveAppearance),
            highlightsIncompleteLines: false
        )
        semanticOutputProcessor.process(
            bytes: bytes,
            configuration: configuration
        ) { [weak self] displayBytes in
            self?.feedProcessedOutput(displayBytes, configuration: configuration)
        }
    }

    func cancelPendingSemanticOutput() {
        semanticOutputProcessor.cancel()
    }

    private func feedProcessedOutput(_ displayBytes: [UInt8], configuration: TerminalSemanticHighlightConfiguration) {
        let terminal = getTerminal()
        let anchor = promptPresentation.anchor(in: terminal, configuration: configuration)
        // One PTY read can scroll thousands of lines. Publish its final viewport
        // only after the cells, cursor and prompt styling have all been updated.
        processingOutput = true
        super.dataReceived(slice: ArraySlice(displayBytes))
        if promptPresentation.finish(in: terminal, anchor: anchor, configuration: configuration) {
            needsDisplay = true
        }
        if let position = pendingScrollPosition {
            pendingScrollPosition = nil
            super.scrolled(source: terminal, yDisp: position)
        }
        processingOutput = false
        onSearchViewportChanged?()
    }

    public override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if onUserInput?(Array(data)) == true {
            return
        }
        super.send(source: source, data: data)
    }

    public func sendProgrammaticInput(_ bytes: [UInt8]) {
        super.send(source: self, data: ArraySlice(bytes))
    }

    private func configureStacioLinkInteraction() {
        linkReporting = .implicit
        linkHighlightMode = .hoverWithModifier
    }

    public override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        guard selectionAutoCopyGate.shouldCopyAfterSelectionChanged() else { return }
        StacioTerminalMouseBehavior.copySelectionToClipboardIfNeeded(
            from: self,
            settingsStore: fontZoomSettingsStore
        )
    }

    public override func scrolled(source terminal: Terminal, yDisp: Int) {
        if processingOutput {
            pendingScrollPosition = yDisp
            return
        }
        super.scrolled(source: terminal, yDisp: yDisp)
        // The default local delegate is self and receives the callback below.
        if terminalDelegate !== self { onSearchViewportChanged?() }
    }

    public override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        if !processingOutput { onSearchViewportChanged?() }
    }

    public override func rightMouseDown(with event: NSEvent) {
        StacioTerminalMouseBehavior.handleRightMouseDown(
            in: self,
            event: event,
            settingsStore: fontZoomSettingsStore,
            contextMenuProvider: contextMenuProvider
        )
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard acceptsLocalFileDrops?() ?? (localFileDropHandler != nil) else {
            return []
        }
        return LocalFileDropHandler.operation(for: sender.draggingPasteboard)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard acceptsLocalFileDrops?() ?? (localFileDropHandler != nil) else {
            return false
        }
        return LocalFileDropHandler.performDrop(from: sender) { [weak self] paths in
            self?.localFileDropHandler?(paths)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateControlScrollZoomMonitor()
        updateLinkInteractionMonitor()
    }

    private func updateControlScrollZoomMonitor() {
        if let controlScrollZoomMonitor {
            NSEvent.removeMonitor(controlScrollZoomMonitor)
            self.controlScrollZoomMonitor = nil
        }
        guard window != nil else { return }
        controlScrollZoomMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  event.modifierFlags.contains(.control),
                  StacioTerminalMouseBehavior.shouldApplyControlScrollZoom(settingsStore: self.fontZoomSettingsStore),
                  let window = self.window,
                  event.window === window,
                  TerminalLinkInteraction.isEventTargetingTerminalSurface(self, event: event)
            else {
                return event
            }
            TerminalFontZoomController.applyControlScrollZoom(
                deltaY: event.deltaY,
                settingsStore: self.fontZoomSettingsStore,
                terminalView: self
            )
            return nil
        }
    }

    private func updateLinkInteractionMonitor() {
        if let linkInteractionMonitor {
            NSEvent.removeMonitor(linkInteractionMonitor)
            self.linkInteractionMonitor = nil
        }
        guard window != nil else { return }
        linkInteractionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: TerminalLinkInteraction.monitoredEventMask
        ) { [weak self] event in
            guard let self,
                  event.window === self.window
            else {
                return event
            }
            if event.type == .leftMouseDown,
               TerminalLinkInteraction.isEventTargetingTerminalSurface(self, event: event) {
                self.selectionAutoCopyGate.beginPointerSelection()
            } else if event.type == .leftMouseUp {
                self.finishPointerSelectionAutoCopyIfNeeded()
            }
            return TerminalLinkInteraction.handleEvent(in: self, event: event)
        }
    }

    private func finishPointerSelectionAutoCopyIfNeeded() {
        guard selectionAutoCopyGate.shouldCopyAfterMouseUp() else { return }
        StacioTerminalMouseBehavior.copySelectionToClipboardIfNeeded(
            from: self,
            settingsStore: fontZoomSettingsStore
        )
    }

    public func performControlScrollZoomForTesting(deltaY: CGFloat) {
        guard StacioTerminalMouseBehavior.shouldApplyControlScrollZoom(settingsStore: fontZoomSettingsStore) else {
            return
        }
        TerminalFontZoomController.applyControlScrollZoom(
            deltaY: deltaY,
            settingsStore: fontZoomSettingsStore,
            terminalView: self
        )
    }
}

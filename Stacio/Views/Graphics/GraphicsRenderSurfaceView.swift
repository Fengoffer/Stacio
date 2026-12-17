import AppKit
import QuartzCore
import CoreVideo
import IOSurface

final class GraphicsRenderSurfaceView: NSView, NSTextInputClient {
    private static let resizeCoordinateMappingGracePeriod: TimeInterval = 0.75
    var preserveInitialDesktopSize = false

    var inputHandler: ((GraphicsInputEvent) -> Void)? {
        didSet {
            cancelPendingResizeDelivery()
            lastSentResize = nil
            sendResizeEventIfNeeded()
        }
    }
    var pasteboardStringProvider: () -> String? = {
        NSPasteboard.general.string(forType: .string)
    }
    /// 真实拖拽文件时的回调。非 nil 时 performDragOperation 走此回调（用于 FilesCoordinator 上传）；
    /// 为 nil 时回退到 inputHandler 的 .fileDrop 事件（保持测试兼容）。
    var onFileDrop: (([String]) -> Void)?
    var onPasteFiles: (([String]) -> Void)?
    var filePasteboardProvider: () -> NSPasteboard = { .general }
    private(set) var pasteGeneration: UInt64 = 0
    private let toastLayer = CATextLayer()
    private var toastHideWorkItem: DispatchWorkItem?
    private(set) var renderedFrameSizeForTesting: CGSize?
    var remotePointerPositionForTesting: CGPoint? { pointerPosition }
    private(set) var remotePointerBitmapSizeForTesting: CGSize?
    private(set) var remotePointerAnchorPointForTesting: CGPoint?
    var isRemotePointerVisibleForTesting: Bool {
        remotePointerPresentation != .hidden
    }
    var usesLocalDefaultPointerForTesting: Bool {
        remotePointerPresentation == .localDefault
    }
    var isSystemCursorHiddenForTesting: Bool {
        remotePointerPresentation == .hidden
    }
    var statusToastTextForTesting: String? {
        toastLayer.string as? String
    }
    var isStatusToastVisibleForTesting: Bool {
        toastLayer.superlayer != nil && toastLayer.isHidden == false
    }
    var hasRenderedImageForTesting: Bool {
        layer?.contents != nil
    }

    var hasRenderedImage: Bool { latestFrameSize != nil }
    private var latestFrameSize: CGSize?
    var onDisplayRefreshRateChanged: ((Int) -> Void)?
    private var refreshRate: Int?
    private var presentationLink: CADisplayLink?
    private var detachedFromWindow = false
    private weak var presentationScreen: NSScreen?
    private var queuedFrame: GraphicsFrame?
    private var readPendingUpdate: (() -> DesktopFrameUpdate?)?
    private struct FrameBuffer {
        let surface: IOSurface
        // Union of every update since this particular buffer was last used.
        var damage: CGRect
    }
    private var frameBuffers: [FrameBuffer] = []

    // CADisplayLink retains its target. The run loop must not own a desktop tab.
    private final class DisplayTarget: NSObject {
        weak var surface: GraphicsRenderSurfaceView?

        @objc func refresh(_ sender: CADisplayLink) {
            guard let surface, surface.presentationLink === sender else { sender.invalidate(); return }
            surface.presentQueuedFrame()
        }
    }
    // AppKit changes the view's window, backing scale and bounds *inside* enter/exit.
    // These are local presentation changes, never a remote monitor hot-plug.
    private var presentingDesktopFullScreen = false
    private var fullScreenExitButton: NSButton?
    private var fullScreenDidEnd: (() -> Void)?
    private var latestMousePosition = CGPoint.zero
    private var pointerPosition: CGPoint?
    private weak var mouseEventWindow: NSWindow?
    // Multiple split panes can share a window. The last visible desktop
    // restores its original setting when the user returns to a terminal.
    private static let mouseEventWindows = NSMapTable<NSWindow, MouseEventRegistration>.weakToStrongObjects()
    private final class MouseEventRegistration {
        var count = 0
        var previouslyEnabled = false
    }
    private var remotePointerPresentation: RemotePointerPresentation = .localDefault
    private var suppressedKeyUpKeyCodes = Set<UInt16>()
    private var activeMouseButtonRawValues = Set<UInt8>()
    private var activeKeyScancodes = Set<ModifierScancode>()
    private var activeModifierScancodes = Set<ModifierScancode>()
    // Defer the Windows key while a local file paste is possible. Releasing a
    // lone Windows key before Ctrl+V would open Start on the remote desktop.
    private var pendingCommand: ModifierScancode?
    private var scrollRemainderX: CGFloat = 0
    private var scrollRemainderY: CGFloat = 0
    private var markedTextStorage = NSMutableAttributedString(string: "")
    private var markedTextSelection = NSRange(location: NSNotFound, length: 0)
    private var currentInterpretedKeyEvent: NSEvent?
    private var currentInterpretationHandled = false
    private var currentInterpretationUsesUnicode = false
    private var compositionWasActive = false
    private var lastSentResize: ResizeSignature?
    private var pendingResize: ResizeSignature?
    private var resizeDeliveryWorkItem: DispatchWorkItem?
    private var optimisticRemoteFrameSize: CGSize?
    private var resizeCoordinateMappingFallbackWorkItem: DispatchWorkItem?
    // The window server owns the only cursor. Drawing a second copy on the
    // desktop leaves a ghost when AppKit changes cursor rects or key windows.
    private(set) var desktopCursor: NSCursor = .arrow
    private lazy var transparentCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        NSColor.clear.set()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: .zero)
    }()

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign {
            pasteGeneration &+= 1
            releaseActiveMouseButtons()
            releaseActiveKeys()
            releaseActiveModifiers()
            suppressedKeyUpKeyCodes.removeAll()
            unmarkText()
        }
        return didResign
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resize
        updateBackingScaleForRendering()
        // The pane can replace a certificate prompt in an already-key window.
        // Track immediately, including before the first AppKit layout pass.
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
            owner: self,
            userInfo: nil
        ))
        setAccessibilityIdentifier("Stacio.Graphics.renderSurface")
        setAccessibilityRole(.image)
        registerForDraggedTypes([.fileURL])
        configureToastLayer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        presentationLink?.invalidate()
    }

    // Never hold the first picture or a dimension change behind a display tick.
    // All patches are composed by the session before reaching this mailbox.
    @discardableResult
    func submit(_ frame: GraphicsFrame) -> Bool {
        guard canPresent(frame) else { return false }
        guard latestFrameSize == CGSize(width: frame.width, height: frame.height) else {
            queuedFrame = nil
            readPendingUpdate = nil
            return display(frame)
        }
        queuedFrame = frame
        schedulePresentation()
        return true
    }

    // The canvas can be read lazily. All patches up to the actual refresh
    // then contribute to one snapshot, without a second frame-rate timer.
    func requestPresentation(_ read: @escaping () -> DesktopFrameUpdate?) {
        readPendingUpdate = read
        schedulePresentation()
    }

    private func schedulePresentation() {
        guard let window, window.isVisible, !window.isMiniaturized, let screen = window.screen,
              !isHiddenOrHasHiddenAncestor, let refreshRate else {
            presentQueuedFrame()
            return
        }
        if presentationLink == nil {
            let target = DisplayTarget()
            target.surface = self
            let link = screen.displayLink(target: target, selector: #selector(DisplayTarget.refresh(_:)))
            let rate = Float(refreshRate)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(30, rate), maximum: rate, preferred: rate)
            link.add(to: .main, forMode: .common)
            presentationLink = link
        }
        if presentationLink?.isPaused == true { presentationLink?.isPaused = false }
    }

    private func presentQueuedFrame() {
        let frame = queuedFrame
        let read = readPendingUpdate
        queuedFrame = nil
        readPendingUpdate = nil
        if let update = read?() {
            display(update.frame, damage: update.changedRegion)
        } else if let frame {
            display(frame)
        } else {
            presentationLink?.isPaused = true
        }
    }

    private func resetPresentationLink() {
        presentationLink?.invalidate()
        presentationLink = nil
        presentQueuedFrame()
    }

    @objc private func displayEnvironmentChanged(_ notification: Notification) {
        updateDisplayRate()
    }

    private func updateDisplayRate() {
        guard let screen = window?.screen else { return }
        let fps = DesktopRefreshRate.limit(screen.maximumFramesPerSecond)
        let visible = !isHiddenOrHasHiddenAncestor && window?.isMiniaturized == false
        if !visible { frameBuffers.removeAll() }
        let target = visible ? fps : min(fps, 15)
        guard target != refreshRate || presentationScreen !== screen else { return }
        resetPresentationLink()
        presentationScreen = screen
        guard target != refreshRate else { return }
        refreshRate = target
        onDisplayRefreshRateChanged?(target)
    }

    @discardableResult
    func display(_ frame: GraphicsFrame, damage: CGRect? = nil) -> Bool {
        guard let image = makeLayerContents(from: frame, damage: damage) else { return false }
        let size = CGSize(width: frame.width, height: frame.height)
        if latestFrameSize != size {
            latestFrameSize = size
            if isInFullScreenMode { window?.invalidateCursorRects(for: self) }
        }
        clearOptimisticRemoteFrameSize()
        renderedFrameSizeForTesting = latestFrameSize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
        sendResizeEventIfNeeded()
        return true
    }

    func sendInputForTesting(_ event: GraphicsInputEvent) {
        inputHandler?(event)
    }

    func simulateFileDropForTesting(paths: [String], at point: NSPoint) {
        latestMousePosition = point
        sendFileDrop(paths: paths, point: point)
    }

    func simulateRegisteredFileDropForTesting(paths: [String], at point: NSPoint) {
        latestMousePosition = point
        if let onFileDrop {
            onFileDrop(paths)
        } else {
            sendFileDrop(paths: paths, point: point)
        }
    }

    func updateRemotePointerPosition(x: Int, y: Int) {
        pointerPosition = localPoint(remoteX: x, remoteY: y)
    }

    func setRemotePointerVisible(_ isVisible: Bool) {
        remotePointerBitmapSizeForTesting = nil
        remotePointerAnchorPointForTesting = nil
        remotePointerPresentation = isVisible ? .localDefault : .hidden
        setDesktopCursor(isVisible ? .arrow : transparentCursor)
    }

    func setRemotePointerBitmap(_ bitmap: GraphicsPointerBitmap) {
        guard bitmap.width > 0,
              bitmap.height > 0,
              bitmap.hotspotX >= 0,
              bitmap.hotspotY >= 0,
              bitmap.hotspotX < bitmap.width,
              bitmap.hotspotY < bitmap.height,
              bitmap.width <= bitmap.rgbaPixels.count / 4 / bitmap.height,
              bitmap.rgbaPixels.count == bitmap.width * bitmap.height * 4,
              let image = makePointerImage(from: bitmap)
        else {
            return
        }
        remotePointerBitmapSizeForTesting = CGSize(width: bitmap.width, height: bitmap.height)
        remotePointerAnchorPointForTesting = CGPoint(
            x: CGFloat(bitmap.hotspotX) / CGFloat(bitmap.width),
            y: CGFloat(bitmap.hotspotY) / CGFloat(bitmap.height)
        )
        // Bitmap pixels and hotspot use the same top-left origin. Keep the
        // natural point size, limiting oversized cursors with one uniform scale.
        let scale = min(1, 128 / CGFloat(max(bitmap.width, bitmap.height)))
        let size = NSSize(width: CGFloat(bitmap.width) * scale, height: CGFloat(bitmap.height) * scale)
        let hotspot = NSPoint(x: CGFloat(bitmap.hotspotX) * scale, y: CGFloat(bitmap.hotspotY) * scale)
        remotePointerPresentation = .bitmap
        setDesktopCursor(NSCursor(image: NSImage(cgImage: image, size: size), hotSpot: hotspot))
    }

    private func setDesktopCursor(_ cursor: NSCursor) {
        desktopCursor = cursor
        guard let window, !isHiddenOrHasHiddenAncestor else { return }
        window.invalidateCursorRects(for: self)
        // A server-side shape change can arrive without any mouse motion.
        // Only replace the current cursor if this surface is still under it.
        guard window.isKeyWindow, window.attachedSheet == nil, let content = window.contentView else { return }
        let location = window.mouseLocationOutsideOfEventStream
        guard content.hitTest(content.superview?.convert(location, from: nil) ?? location) === self else { return }
        self.cursor(at: convert(location, from: nil)).set()
    }

    // Use AppKit's view-level full screen so only the active desktop moves.
    // The existing session and its input/clipboard callbacks stay attached.
    func presentDesktopFullScreen(on screen: NSScreen, didEnd: @escaping () -> Void) {
        guard !presentingDesktopFullScreen, !isInFullScreenMode, let hostWindow = window else { return }
        presentingDesktopFullScreen = true
        cancelPendingResizeDelivery()
        clearOptimisticRemoteFrameSize()
        let presentation: NSApplication.PresentationOptions = [.autoHideMenuBar, .autoHideDock]
        releaseActiveInputForFocusLoss()
        guard enterFullScreenMode(screen, withOptions: [
            .fullScreenModeAllScreens: false,
            .fullScreenModeApplicationPresentationOptions: presentation.rawValue,
            .fullScreenModeWindowLevel: NSWindow.Level.normal.rawValue
        ]) else {
            presentingDesktopFullScreen = false
            sendResizeEventIfNeeded()
            showStatusToast("暂时无法进入全屏。")
            return
        }
        fullScreenDidEnd = didEnd
        layer?.contentsGravity = .resizeAspect
        window?.invalidateCursorRects(for: self)
        NotificationCenter.default.addObserver(self, selector: #selector(hostWindowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: hostWindow)
        let button = NSButton(title: "退出全屏", target: self, action: #selector(dismissDesktopFullScreen))
        button.identifier = NSUserInterfaceItemIdentifier("Stacio.Graphics.tools.exitFullScreen")
        button.toolTip = "退出全屏 (⌃⌘F)"
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.image = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.refusesFirstResponder = true
        button.sizeToFit()
        button.setFrameOrigin(NSPoint(x: floor((bounds.width - button.frame.width) / 2), y: 12))
        button.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        button.isHidden = true
        addSubview(button)
        fullScreenExitButton = button
        window?.makeFirstResponder(self)
    }

    @objc private func hostWindowWillClose(_ notification: Notification) {
        dismissDesktopFullScreen()
    }

    @objc func dismissDesktopFullScreen() {
        guard let didEnd = fullScreenDidEnd else { return }
        fullScreenDidEnd = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        fullScreenExitButton?.removeFromSuperview()
        fullScreenExitButton = nil
        releaseActiveInputForFocusLoss()
        if isInFullScreenMode { exitFullScreenMode(options: nil) }
        layer?.contentsGravity = .resize
        if let superview { frame = superview.bounds }
        presentingDesktopFullScreen = false
        sendResizeEventIfNeeded()
        if !isHiddenOrHasHiddenAncestor { window?.makeFirstResponder(self) }
        didEnd()
    }

    private func handleFullScreenShortcut(_ event: NSEvent) -> Bool {
        guard fullScreenExitButton != nil, event.type == .keyDown, event.keyCode == 3,
              event.modifierFlags.intersection([.command, .control, .shift, .option]) == [.control, .command]
        else { return false }
        dismissDesktopFullScreen()
        suppressedKeyUpKeyCodes.insert(event.keyCode)
        return true
    }

    func releaseActiveInputForFocusLoss() {
        fullScreenExitButton?.isHidden = true
        pasteGeneration &+= 1
        releaseActiveMouseButtons()
        releaseActiveKeys()
        releaseActiveModifiers()
        suppressedKeyUpKeyCodes.removeAll()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        sendResizeEventIfNeeded()
    }

    private static let displayNotifications = [NSWindow.didChangeScreenNotification,
                                               NSWindow.didMiniaturizeNotification,
                                               NSWindow.didDeminiaturizeNotification]

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            let center = NotificationCenter.default
            for name in Self.displayNotifications { center.removeObserver(self, name: name, object: window) }
            center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        detachedFromWindow = newWindow == nil
        if detachedFromWindow { cancelPendingResizeDelivery() }
        resetPresentationLink()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            let center = NotificationCenter.default
            for name in Self.displayNotifications {
                center.addObserver(self, selector: #selector(displayEnvironmentChanged(_:)), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(displayEnvironmentChanged(_:)),
                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
            updateDisplayRate()
        } else if !presentingDesktopFullScreen, let rate = refreshRate {
            frameBuffers.removeAll()
            presentationScreen = nil
            if rate > 15 {
                refreshRate = 15
                onDisplayRefreshRateChanged?(15)
            }
        }
        updateMouseEventWindow()
        updateBackingScaleForRendering()
        if !isHiddenOrHasHiddenAncestor { window?.makeFirstResponder(self) }
        sendResizeEventIfNeeded()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateDisplayRate()
        updateMouseEventWindow()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateDisplayRate()
        updateMouseEventWindow()
    }

    private func updateMouseEventWindow() {
        let visibleWindow = isHiddenOrHasHiddenAncestor ? nil : window
        guard visibleWindow !== mouseEventWindow else { return }
        if let previous = mouseEventWindow, let registration = Self.mouseEventWindows.object(forKey: previous) {
            registration.count -= 1
            if registration.count == 0 {
                previous.acceptsMouseMovedEvents = registration.previouslyEnabled
                Self.mouseEventWindows.removeObject(forKey: previous)
            }
        }
        mouseEventWindow = visibleWindow
        guard let visibleWindow else { return }
        let registration = Self.mouseEventWindows.object(forKey: visibleWindow) ?? MouseEventRegistration()
        if registration.count == 0 {
            registration.previouslyEnabled = visibleWindow.acceptsMouseMovedEvents
            Self.mouseEventWindows.setObject(registration, forKey: visibleWindow)
        }
        registration.count += 1
        visibleWindow.acceptsMouseMovedEvents = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDisplayRate()
        updateBackingScaleForRendering()
        sendResizeEventIfNeeded()
    }

    override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        pointerPosition = nil
    }

    // A fixed-size VNC desktop or an outstanding RDP resize can leave black
    // bars in full screen. Draw and hit-test against the same aspect-fit rect.
    var desktopRect: NSRect {
        guard isInFullScreenMode, let size = latestFrameSize else { return bounds }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    private func cursor(at point: NSPoint) -> NSCursor {
        if let button = fullScreenExitButton, !button.isHidden, button.frame.contains(point) { return .arrow }
        return desktopRect.contains(point) ? desktopCursor : .arrow
    }

    override func cursorUpdate(with event: NSEvent) {
        cursor(at: convert(event.locationInWindow, from: nil)).set()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let rect = visibleRect.intersection(desktopRect)
        if !rect.isEmpty { addCursorRect(rect, cursor: desktopCursor) }
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard !isHiddenOrHasHiddenAncestor, visibleRect.contains(point) else { return }
        if let button = fullScreenExitButton {
            button.isHidden = point.y > (button.isHidden ? 10 : button.frame.maxY + 10)
            if window?.isKeyWindow == true {
                let desired = cursor(at: point)
                if NSCursor.current !== desired { desired.set() }
            }
            guard desktopRect.contains(point), button.isHidden || !button.frame.contains(point) else { return }
        }
        sendMouseMove(event)
    }

    override func mouseDragged(with event: NSEvent) {
        sendMouseMove(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendMouseMove(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        sendMouseMove(event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouseButton(.left, isPressed: true, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        sendMouseButton(.left, isPressed: false, event: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouseButton(.right, isPressed: true, event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        sendMouseButton(.right, isPressed: false, event: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouseButton(mouseButton(for: event), isPressed: true, event: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        sendMouseButton(mouseButton(for: event), isPressed: false, event: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isInFullScreenMode || desktopRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        let point = remotePoint(for: event)
        let (deltaX, deltaY) = accumulateScrollDeltas(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY
        )
        guard deltaX != 0 || deltaY != 0 else { return }
        inputHandler?(
            .scroll(
                deltaX: deltaX,
                deltaY: deltaY,
                x: point.x,
                y: point.y
            )
        )
    }

    func accumulateScrollDeltas(deltaX: CGFloat, deltaY: CGFloat) -> (Int, Int) {
        scrollRemainderX += deltaX
        scrollRemainderY += deltaY
        let integralX = Int(scrollRemainderX.rounded(.towardZero))
        let integralY = Int(scrollRemainderY.rounded(.towardZero))
        scrollRemainderX -= CGFloat(integralX)
        scrollRemainderY -= CGFloat(integralY)
        return (integralX, integralY)
    }

    @objc func paste(_ sender: Any?) {
        if let onPasteFiles {
            let paths = Self.fileDropPaths(from: filePasteboardProvider())
            if !paths.isEmpty {
                onPasteFiles(paths)
                return
            }
        }
        if let text = pasteboardStringProvider(), !text.isEmpty {
            inputHandler?(.clipboardTextPaste(text))
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, handleFullScreenShortcut(event) || handleFilePasteShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    private func handleFilePasteShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 9, let onPasteFiles else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
        guard flags == .command || flags == .control else { return false }
        let paths = Self.fileDropPaths(from: filePasteboardProvider())
        guard !paths.isEmpty else { return false }
        if !event.isARepeat {
            suppressedKeyUpKeyCodes.insert(event.keyCode)
            onPasteFiles(paths)
        }
        return true
    }

    func beginFilePaste() -> UInt64 {
        pasteGeneration &+= 1
        releaseActiveModifiers()
        return pasteGeneration
    }

    override func keyDown(with event: NSEvent) {
        if handleFullScreenShortcut(event) || handleFilePasteShortcut(event) { return }
        flushPendingCommand()
        if isPasteShortcut(event) {
            guard suppressedKeyUpKeyCodes.insert(event.keyCode).inserted else {
                return
            }
            if let text = pasteboardStringProvider(),
               text.isEmpty == false {
                inputHandler?(.clipboardTextPaste(text))
            }
            return
        }
        let physicalShortcutFlags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option])
        if physicalShortcutFlags.isEmpty == false {
            sendKey(event, isPressed: true)
            return
        }

        currentInterpretedKeyEvent = event
        currentInterpretationHandled = false
        currentInterpretationUsesUnicode = false
        interpretKeyEvents([event])
        if currentInterpretationHandled == false {
            sendKey(event, isPressed: true)
        } else if currentInterpretationUsesUnicode {
            suppressedKeyUpKeyCodes.insert(event.keyCode)
        }
        currentInterpretedKeyEvent = nil
    }

    override func keyUp(with event: NSEvent) {
        if suppressedKeyUpKeyCodes.remove(event.keyCode) != nil {
            return
        }
        sendKey(event, isPressed: false)
    }

    override func flagsChanged(with event: NSEvent) {
        guard let modifier = Self.modifierScancode(forMacKeyCode: event.keyCode) else { return }
        let scancode = ModifierScancode(scancode: modifier.scancode, isExtended: modifier.isExtended)
        flushPendingCommand()
        if event.keyCode == 57 {
            inputHandler?(.key(scancode: scancode.scancode, isExtended: scancode.isExtended, isPressed: true))
            inputHandler?(.key(scancode: scancode.scancode, isExtended: scancode.isExtended, isPressed: false))
            return
        }
        // modifierFlags is aggregate across the left and right physical keys.
        // Track the keyCode that generated this flagsChanged event so releasing
        // one side still sends key-up while the opposite side remains held.
        if activeModifierScancodes.remove(scancode) != nil {
            inputHandler?(.key(scancode: scancode.scancode, isExtended: scancode.isExtended, isPressed: false))
            return
        }
        guard event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .contains(modifier.flag)
        else { return }
        if modifier.flag == .command && onPasteFiles != nil && filePasteboardProvider().types?.contains(.fileURL) == true {
            pendingCommand = scancode
            return
        }
        activeModifierScancodes.insert(scancode)
        inputHandler?(.key(scancode: scancode.scancode, isExtended: scancode.isExtended, isPressed: true))
    }

    // MARK: - NSTextInputClient / IME

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let attributed = string as? NSAttributedString {
            text = attributed.string
        } else if let plain = string as? String {
            text = plain
        } else {
            return
        }
        guard text.isEmpty == false else { return }

        let requiresUnicode = compositionWasActive
            || text.unicodeScalars.contains(where: { $0.value > 0x7F })
        currentInterpretationHandled = true
        if requiresUnicode || currentInterpretedKeyEvent == nil {
            currentInterpretationUsesUnicode = true
            inputHandler?(.unicodeText(text))
        } else if let event = currentInterpretedKeyEvent {
            sendKey(event, isPressed: true)
        }
        markedTextStorage = NSMutableAttributedString(string: "")
        markedTextSelection = NSRange(location: NSNotFound, length: 0)
        compositionWasActive = false
    }

    override func doCommand(by selector: Selector) {
        guard let event = currentInterpretedKeyEvent else { return }
        currentInterpretationHandled = true
        currentInterpretationUsesUnicode = false
        sendKey(event, isPressed: true)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let attributed: NSAttributedString
        if let value = string as? NSAttributedString {
            attributed = value
        } else if let value = string as? String {
            attributed = NSAttributedString(string: value)
        } else {
            return
        }
        markedTextStorage = NSMutableAttributedString(attributedString: attributed)
        markedTextSelection = selectedRange
        compositionWasActive = true
        currentInterpretationHandled = true
        currentInterpretationUsesUnicode = true
    }

    func unmarkText() {
        markedTextStorage = NSMutableAttributedString(string: "")
        markedTextSelection = NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange {
        markedTextSelection.location == NSNotFound
            ? NSRange(location: 0, length: 0)
            : markedTextSelection
    }

    func markedRange() -> NSRange {
        markedTextStorage.length == 0
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: markedTextStorage.length)
    }

    func hasMarkedText() -> Bool {
        markedTextStorage.length > 0
    }

    func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        guard range.location != NSNotFound,
              NSMaxRange(range) <= markedTextStorage.length else { return nil }
        actualRange?.pointee = range
        return markedTextStorage.attributedSubstring(from: range)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(
        forCharacterRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSRect {
        actualRange?.pointee = NSRange(location: 0, length: 0)
        guard let window else { return .zero }
        let localRect = NSRect(
            x: min(max(0, latestMousePosition.x), bounds.maxX),
            y: min(max(0, latestMousePosition.y), bounds.maxY),
            width: 1,
            height: max(16, NSFont.systemFontSize + 4)
        )
        return window.convertToScreen(convert(localRect, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggedFilePaths(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = draggedFilePaths(from: sender)
        guard paths.isEmpty == false else { return false }
        if let onFileDrop {
            onFileDrop(paths)
            return true
        }
        let point = convert(sender.draggingLocation, from: nil)
        sendFileDrop(paths: paths, point: point)
        return true
    }

    // CALayer can present BGRA IOSurfaces directly. Never overwrite either the
    // current layer contents or a previous frame still used by WindowServer.
    private func copyIntoFrameBuffer(_ frame: GraphicsFrame, damage: CGRect?) -> IOSurface? {
        if let first = frameBuffers.first?.surface, first.width != frame.width || first.height != frame.height {
            frameBuffers.removeAll()
        }
        let bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        let changed = damage.flatMap { bounds.contains($0) && !$0.isEmpty ? $0.integral : nil } ?? bounds
        for index in frameBuffers.indices {
            frameBuffers[index].damage = frameBuffers[index].damage.union(changed)
        }
        let current = layer?.contents as? IOSurface
        let index: Int
        if let available = frameBuffers.firstIndex(where: { $0.surface !== current && !$0.surface.isInUse }) {
            index = available
        } else {
            guard frameBuffers.count < 3, frame.width * frame.height <= 4096 * 2560,
                  let created = IOSurface(properties: [.width: frame.width, .height: frame.height,
                      .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
            index = frameBuffers.count
            frameBuffers.append(FrameBuffer(surface: created, damage: bounds))
        }
        let buffer = frameBuffers[index].surface
        let region = frameBuffers[index].damage
        let stride = buffer.bytesPerRow
        let rowBytes = Int(region.width) * 4
        let offset = Int(region.minX) * 4
        guard stride >= frame.width * 4, buffer.lock(options: [], seed: nil) == KERN_SUCCESS else { return nil }
        let destination = buffer.baseAddress
        frame.pixels.withUnsafeBytes { bytes in
            guard let source = bytes.baseAddress else { return }
            if stride == rowBytes && frame.bytesPerRow == rowBytes && region == bounds {
                destination.copyMemory(from: source, byteCount: rowBytes * frame.height)
            } else {
                for row in Int(region.minY)..<Int(region.maxY) {
                    destination.advanced(by: row * stride + offset).copyMemory(
                        from: source.advanced(by: row * frame.bytesPerRow + offset), byteCount: rowBytes)
                }
            }
        }
        guard buffer.unlock(options: [], seed: nil) == KERN_SUCCESS else { return nil }
        frameBuffers[index].damage = .null
        return buffer
    }

    private func canPresent(_ frame: GraphicsFrame) -> Bool {
        frame.pixelFormat == .bgra8Unorm &&
            (1...8192).contains(frame.width) && (1...8192).contains(frame.height) &&
            frame.bytesPerRow >= frame.width * 4 && frame.pixels.count / frame.bytesPerRow >= frame.height
    }

    private func makeLayerContents(from frame: GraphicsFrame, damage: CGRect?) -> AnyObject? {
        guard canPresent(frame) else { return nil }
        if !detachedFromWindow, !isHiddenOrHasHiddenAncestor, window?.isMiniaturized != true,
           let buffer = copyIntoFrameBuffer(frame, damage: damage) { return buffer }
        guard let provider = CGDataProvider(data: frame.pixels as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        )
        return CGImage(
            width: frame.width,
            height: frame.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: frame.bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func makePointerImage(from bitmap: GraphicsPointerBitmap) -> CGImage? {
        guard let provider = CGDataProvider(data: bitmap.rgbaPixels as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        )
        return CGImage(
            width: bitmap.width,
            height: bitmap.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bitmap.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func configureToastLayer() {
        toastLayer.fontSize = 13
        toastLayer.foregroundColor = NSColor.white.cgColor
        toastLayer.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        toastLayer.cornerRadius = 6
        toastLayer.alignmentMode = .center
        toastLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        toastLayer.isHidden = true
    }

    /// 在渲染层顶部显示临时 Toast 消息（默认 3 秒后消失）。
    func showStatusToast(_ message: String, duration: TimeInterval = 3.0) {
        toastHideWorkItem?.cancel()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium)
        ]
        let textSize = (message as NSString).size(withAttributes: attributes)
        let padding: CGFloat = 12
        let toastWidth = textSize.width + padding * 2
        let toastHeight = textSize.height + padding
        let toastX = max(8, (bounds.width - toastWidth) / 2)
        let toastY = max(8, bounds.height - toastHeight - 16)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toastLayer.frame = CGRect(x: toastX, y: toastY, width: toastWidth, height: toastHeight)
        toastLayer.string = message
        toastLayer.isHidden = false
        if toastLayer.superlayer == nil {
            layer?.addSublayer(toastLayer)
        }
        CATransaction.commit()
        let workItem = DispatchWorkItem { [weak self] in
            self?.hideStatusToast()
        }
        toastHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)
    }

    private func hideStatusToast() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toastLayer.isHidden = true
        CATransaction.commit()
    }

    private func sendResizeEventIfNeeded() {
        guard !presentingDesktopFullScreen, !detachedFromWindow, bounds.width >= 1, bounds.height >= 1,
              let inputHandler else {
            cancelPendingResizeDelivery()
            return
        }
        let scale = backingScaleForRendering()
        let resize = ResizeSignature(
            width: Int((bounds.width * scale).rounded()),
            height: Int((bounds.height * scale).rounded()),
            scalePercent: Int((scale * 100).rounded())
        )
        // Repeated video frames must not keep restarting the layout debounce.
        guard pendingResize != resize else { return }
        // RDP already negotiated the saved size. Initial pane layout (including
        // Retina backing changes) is not a request to resize the Windows desktop.
        if preserveInitialDesktopSize && (latestFrameSize == nil || lastSentResize == nil) {
            lastSentResize = resize
            return
        }
        guard latestFrameSize != nil else {
            guard resize != lastSentResize else {
                cancelPendingResizeDelivery()
                return
            }
            if lastSentResize == nil {
                deliverResize(resize, inputHandler: inputHandler)
            } else {
                pendingResize = resize
                schedulePendingResizeDelivery()
            }
            return
        }
        if lastSentResize == nil,
           latestFrameSize.map({
               Int($0.width.rounded()) == resize.width && Int($0.height.rounded()) == resize.height
           }) == true {
            return
        }
        guard resize != lastSentResize else {
            cancelPendingResizeDelivery()
            return
        }
        guard lastSentResize != nil else {
            deliverResize(resize, inputHandler: inputHandler)
            return
        }
        pendingResize = resize
        schedulePendingResizeDelivery()
    }

    private func schedulePendingResizeDelivery() {
        resizeDeliveryWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.deliverPendingResize()
        }
        resizeDeliveryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: workItem)
    }

    private func cancelPendingResizeDelivery() {
        pendingResize = nil
        resizeDeliveryWorkItem?.cancel()
        resizeDeliveryWorkItem = nil
    }

    private func deliverPendingResize() {
        guard let resize = pendingResize,
              let inputHandler
        else {
            return
        }
        pendingResize = nil
        resizeDeliveryWorkItem = nil
        guard resize != lastSentResize else { return }
        deliverResize(resize, inputHandler: inputHandler)
    }

    private func deliverResize(_ resize: ResizeSignature, inputHandler: (GraphicsInputEvent) -> Void) {
        lastSentResize = resize
        beginOptimisticCoordinateMapping(for: resize)
        inputHandler(
            .resize(
                width: resize.width,
                height: resize.height,
                scaleFactor: Double(resize.scalePercent) / 100.0
            )
        )
    }

    private func beginOptimisticCoordinateMapping(for resize: ResizeSignature) {
        guard !preserveInitialDesktopSize, latestFrameSize != nil else { return }
        let requestedSize = CGSize(width: resize.width, height: resize.height)
        optimisticRemoteFrameSize = requestedSize
        resizeCoordinateMappingFallbackWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard self?.optimisticRemoteFrameSize == requestedSize else { return }
            self?.optimisticRemoteFrameSize = nil
            self?.resizeCoordinateMappingFallbackWorkItem = nil
        }
        resizeCoordinateMappingFallbackWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.resizeCoordinateMappingGracePeriod,
            execute: workItem
        )
    }

    private func clearOptimisticRemoteFrameSize() {
        optimisticRemoteFrameSize = nil
        resizeCoordinateMappingFallbackWorkItem?.cancel()
        resizeCoordinateMappingFallbackWorkItem = nil
    }

    private func updateBackingScaleForRendering() {
        let scale = backingScaleForRendering()
        layer?.contentsScale = scale
        toastLayer.contentsScale = scale
    }

    private func backingScaleForRendering() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    }

    private func sendMouseMove(_ event: NSEvent) {
        if isInFullScreenMode, activeMouseButtonRawValues.isEmpty,
           [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(event.type) { return }
        let point = remotePoint(for: event)
        inputHandler?(.mouseMoved(x: point.x, y: point.y))
    }

    private func sendMouseButton(_ button: GraphicsMouseButton, isPressed: Bool, event: NSEvent) {
        if isInFullScreenMode {
            if isPressed {
                guard desktopRect.contains(convert(event.locationInWindow, from: nil)) else { return }
            } else if !activeMouseButtonRawValues.contains(button.rawValue) { return }
        }
        flushPendingCommand()
        let point = remotePoint(for: event)
        if isPressed {
            activeMouseButtonRawValues.insert(button.rawValue)
        } else {
            activeMouseButtonRawValues.remove(button.rawValue)
        }
        inputHandler?(.mouseButton(button: button, isPressed: isPressed, x: point.x, y: point.y))
    }

    private func remotePoint(for event: NSEvent) -> (x: Int, y: Int) {
        let point = convert(event.locationInWindow, from: nil)
        latestMousePosition = point
        pointerPosition = point
        return remotePoint(forLocalPoint: point)
    }

    private func remotePoint(forLocalPoint point: CGPoint) -> (x: Int, y: Int) {
        coordinates(for: point, in: remoteFrameSizeForPointerMapping())
    }

    private func coordinates(for point: CGPoint, in frameSize: CGSize) -> (x: Int, y: Int) {
        let rect = desktopRect
        let x = Int(((point.x - rect.minX) / max(1, rect.width) * frameSize.width).rounded())
        let y = Int(((point.y - rect.minY) / max(1, rect.height) * frameSize.height).rounded())
        return (
            x: max(0, min(max(0, Int(frameSize.width) - 1), x)),
            y: max(0, min(max(0, Int(frameSize.height) - 1), y))
        )
    }

    private func releaseActiveMouseButtons() {
        let buttons = activeMouseButtonRawValues
            .sorted()
            .compactMap(GraphicsMouseButton.init(rawValue:))
        activeMouseButtonRawValues.removeAll()
        let point = remotePoint(forLocalPoint: latestMousePosition)
        for button in buttons {
            inputHandler?(
                .mouseButton(
                    button: button,
                    isPressed: false,
                    x: point.x,
                    y: point.y
                )
            )
        }
    }

    private func localPoint(remoteX: Int, remoteY: Int) -> CGPoint {
        let frameSize = remoteFrameSizeForPointerMapping()
        let frameWidth = max(1, frameSize.width)
        let frameHeight = max(1, frameSize.height)
        let rect = desktopRect
        return CGPoint(
            x: rect.minX + min(1, max(0, CGFloat(remoteX) / frameWidth)) * rect.width,
            y: rect.minY + min(1, max(0, CGFloat(remoteY) / frameHeight)) * rect.height
        )
    }

    private func mouseButton(for event: NSEvent) -> GraphicsMouseButton {
        switch event.buttonNumber {
        case 2:
            return .middle
        case 3:
            return .x1
        case 4:
            return .x2
        default:
            return .middle
        }
    }

    private func sendKey(_ event: NSEvent, isPressed: Bool) {
        guard let mapping = Self.pcScancode(forMacKeyCode: event.keyCode) else { return }
        let scancode = ModifierScancode(
            scancode: mapping.scancode,
            isExtended: mapping.isExtended
        )
        if isPressed {
            activeKeyScancodes.insert(scancode)
        } else {
            activeKeyScancodes.remove(scancode)
        }
        inputHandler?(.key(scancode: mapping.scancode, isExtended: mapping.isExtended, isPressed: isPressed))
    }

    private func releaseActiveKeys() {
        let keys = activeKeyScancodes.sorted {
            ($0.scancode, $0.isExtended ? 1 : 0) < ($1.scancode, $1.isExtended ? 1 : 0)
        }
        activeKeyScancodes.removeAll()
        for key in keys {
            inputHandler?(.key(scancode: key.scancode, isExtended: key.isExtended, isPressed: false))
        }
    }

    private func flushPendingCommand() {
        guard let command = pendingCommand else { return }
        pendingCommand = nil
        activeModifierScancodes.insert(command)
        inputHandler?(.key(scancode: command.scancode, isExtended: command.isExtended, isPressed: true))
    }

    private func releaseActiveModifiers() {
        pendingCommand = nil
        let modifiers = activeModifierScancodes.sorted {
            ($0.scancode, $0.isExtended ? 1 : 0) < ($1.scancode, $1.isExtended ? 1 : 0)
        }
        activeModifierScancodes.removeAll()
        for modifier in modifiers {
            inputHandler?(.key(scancode: modifier.scancode, isExtended: modifier.isExtended, isPressed: false))
        }
    }

    private func isPasteShortcut(_ event: NSEvent) -> Bool {
        event.keyCode == 9 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
    }

    private func sendFileDrop(paths: [String], point: NSPoint) {
        guard paths.isEmpty == false else { return }
        let location = coordinates(for: point, in: remoteFrameSizeForCoordinateMapping())
        inputHandler?(.fileDrop(paths: paths, x: location.x, y: location.y))
    }

    private func remoteFrameSizeForCoordinateMapping() -> CGSize {
        if let optimisticRemoteFrameSize {
            return optimisticRemoteFrameSize
        }
        if let latestFrameSize {
            return latestFrameSize
        }
        if let lastSentResize {
            return CGSize(width: lastSentResize.width, height: lastSentResize.height)
        }
        return CGSize(width: max(1, bounds.width), height: max(1, bounds.height))
    }

    private func remoteFrameSizeForPointerMapping() -> CGSize {
        if let latestFrameSize {
            return latestFrameSize
        }
        if let lastSentResize {
            return CGSize(width: lastSentResize.width, height: lastSentResize.height)
        }
        return CGSize(width: max(1, bounds.width), height: max(1, bounds.height))
    }

    private func draggedFilePaths(from sender: NSDraggingInfo) -> [String] {
        Self.fileDropPaths(from: sender.draggingPasteboard)
    }

    static func fileDropPaths(from pasteboard: NSPasteboard) -> [String] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ])?
            .compactMap { ($0 as? URL)?.path } ?? []
    }

    private static func pcScancode(forMacKeyCode keyCode: UInt16) -> (scancode: UInt16, isExtended: Bool)? {
        switch keyCode {
        case 0: return (0x1E, false) // A
        case 1: return (0x1F, false) // S
        case 2: return (0x20, false) // D
        case 3: return (0x21, false) // F
        case 4: return (0x23, false) // H
        case 5: return (0x22, false) // G
        case 6: return (0x2C, false) // Z
        case 7: return (0x2D, false) // X
        case 8: return (0x2E, false) // C
        case 9: return (0x2F, false) // V
        case 11: return (0x30, false) // B
        case 12: return (0x10, false) // Q
        case 13: return (0x11, false) // W
        case 14: return (0x12, false) // E
        case 15: return (0x13, false) // R
        case 16: return (0x15, false) // Y
        case 17: return (0x14, false) // T
        case 18: return (0x02, false) // 1
        case 19: return (0x03, false) // 2
        case 20: return (0x04, false) // 3
        case 21: return (0x05, false) // 4
        case 22: return (0x07, false) // 6
        case 23: return (0x06, false) // 5
        case 24: return (0x0D, false) // =
        case 25: return (0x09, false) // 9
        case 26: return (0x08, false) // 7
        case 27: return (0x0C, false) // -
        case 28: return (0x0A, false) // 8
        case 29: return (0x0B, false) // 0
        case 30: return (0x1B, false) // ]
        case 31: return (0x18, false) // O
        case 32: return (0x16, false) // U
        case 33: return (0x1A, false) // [
        case 34: return (0x17, false) // I
        case 35: return (0x19, false) // P
        case 36: return (0x1C, false) // Return
        case 37: return (0x26, false) // L
        case 38: return (0x24, false) // J
        case 39: return (0x28, false) // '
        case 40: return (0x25, false) // K
        case 41: return (0x27, false) // ;
        case 42: return (0x2B, false) // \
        case 43: return (0x33, false) // ,
        case 44: return (0x35, false) // /
        case 45: return (0x31, false) // N
        case 46: return (0x32, false) // M
        case 47: return (0x34, false) // .
        case 48: return (0x0F, false) // Tab
        case 49: return (0x39, false) // Space
        case 50: return (0x29, false) // `
        case 51: return (0x0E, false) // Backspace
        case 53: return (0x01, false) // Escape
        case 54: return (0x5C, true) // Right Command as Windows key
        case 55: return (0x5B, true) // Left Command as Windows key
        case 56: return (0x2A, false) // Left Shift
        case 60: return (0x36, false) // Right Shift
        case 58: return (0x38, false) // Left Option as Alt
        case 61: return (0x38, true) // Right Option as AltGr
        case 59: return (0x1D, false) // Left Control
        case 62: return (0x1D, true) // Right Control
        case 57: return (0x3A, false) // Caps Lock
        case 65: return (0x53, false) // Numpad .
        case 67: return (0x37, false) // Numpad *
        case 69: return (0x4E, false) // Numpad +
        case 71: return (0x45, false) // Num Lock
        case 75: return (0x35, true) // Numpad /
        case 76: return (0x1C, true) // Numpad Enter
        case 78: return (0x4A, false) // Numpad -
        case 81: return (0x4E, false) // Numpad =
        case 82: return (0x52, false) // Numpad 0
        case 83: return (0x4F, false) // Numpad 1
        case 84: return (0x50, false) // Numpad 2
        case 85: return (0x51, false) // Numpad 3
        case 86: return (0x4B, false) // Numpad 4
        case 87: return (0x4C, false) // Numpad 5
        case 88: return (0x4D, false) // Numpad 6
        case 89: return (0x47, false) // Numpad 7
        case 91: return (0x48, false) // Numpad 8
        case 92: return (0x49, false) // Numpad 9
        case 96: return (0x3F, false) // F5
        case 97: return (0x40, false) // F6
        case 98: return (0x41, false) // F7
        case 99: return (0x3D, false) // F3
        case 100: return (0x42, false) // F8
        case 101: return (0x43, false) // F9
        case 103: return (0x57, false) // F11
        case 105: return (0x46, false) // F13 as Scroll Lock
        case 109: return (0x44, false) // F10
        case 111: return (0x58, false) // F12
        case 115: return (0x47, true) // Home
        case 116: return (0x49, true) // Page Up
        case 117: return (0x53, true) // Forward Delete
        case 118: return (0x3E, false) // F4
        case 119: return (0x4F, true) // End
        case 120: return (0x3C, false) // F2
        case 121: return (0x51, true) // Page Down
        case 122: return (0x3B, false) // F1
        case 123: return (0x4B, true) // Left
        case 124: return (0x4D, true) // Right
        case 125: return (0x50, true) // Down
        case 126: return (0x48, true) // Up
        default: return nil
        }
    }

    private static func modifierScancode(
        forMacKeyCode keyCode: UInt16
    ) -> (scancode: UInt16, isExtended: Bool, flag: NSEvent.ModifierFlags)? {
        switch keyCode {
        case 56:
            return (0x2A, false, .shift)
        case 60:
            return (0x36, false, .shift)
        case 58:
            return (0x38, false, .option)
        case 61:
            return (0x38, true, .option)
        case 59:
            return (0x1D, false, .control)
        case 62:
            return (0x1D, true, .control)
        case 54:
            return (0x5C, true, .command)
        case 55:
            return (0x5B, true, .command)
        case 57:
            return (0x3A, false, .capsLock)
        default:
            return nil
        }
    }
}

private struct ResizeSignature: Equatable {
    let width: Int
    let height: Int
    let scalePercent: Int
}

private struct ModifierScancode: Hashable {
    let scancode: UInt16
    let isExtended: Bool
}

private enum RemotePointerPresentation {
    case localDefault
    case hidden
    case bitmap
}

import AppKit
import CryptoKit
import IOSurface
import StacioCoreBindings
import XCTest
@testable import StacioApp

@MainActor
final class DesktopGatewayLoopbackTests: XCTestCase {
    private let extended = ProcessInfo.processInfo.environment["STACIO_RDP_EXTENDED"] == "1"

    private func lookup(_ id: String, _ view: NSView) -> NSView? {
        if view.identifier?.rawValue == id { return view }
        for child in view.subviews { if let found = lookup(id, child) { return found } }
        return nil
    }

    private func exerciseRDPTools(in pane: GraphicsSessionPaneViewController, fixture: URL) throws {
        let window = try XCTUnwrap(pane.view.window)
        let root = try XCTUnwrap(window.contentView)
        let original = pane.runtimeID
        let client = try XCTUnwrap(pane.activeRDPClient)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("rdpsnd-negotiated").path))
        let attempts = try Data(contentsOf: fixture.appendingPathComponent("rdp-connections"))
        func waitUntil(_ check: () -> Bool) throws {
            let end = Date().addingTimeInterval(12)
            while Date() < end && !check() { RunLoop.main.run(until: Date().addingTimeInterval(0.025)) }
            _ = try XCTUnwrap(check() ? true : nil, pane.statusToastTextForTesting ?? pane.visibleTextSnapshotForTesting)
        }
        let folder = try XCTUnwrap(lookup("Stacio.RDP.tools.folder", root) as? NSButton)
        func change(_ directory: URL?) throws {
            folder.performClick(nil)
            let sheet = try XCTUnwrap(window.attachedSheet)
            let form = try XCTUnwrap(sheet.contentViewController as? RDPDesktopOptionsViewController)
            if let directory { form.selectFolder(directory) }
            else { try XCTUnwrap(lookup("Stacio.RDP.live.remove", form.view) as? NSButton).performClick(nil) }
            let apply = try XCTUnwrap(lookup("Stacio.RDP.live.apply", form.view) as? NSButton)
            XCTAssertFalse(apply.title.contains("重连"))
            XCTAssertTrue(apply.isEnabled)
            apply.performClick(nil)
            try waitUntil { window.attachedSheet == nil }
        }
        let first = fixture.appendingPathComponent("第一份资料")
        let second = fixture.appendingPathComponent("第二个目录 ", isDirectory: true)
        let sibling = fixture.appendingPathComponent("第二个目录", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let untouched = sibling.appendingPathComponent("probe.txt")
        try Data("unselected".utf8).write(to: untouched)
        let closed = fixture.appendingPathComponent("drive-close")
        let removed = fixture.appendingPathComponent("drive-removed")
        let read = fixture.appendingPathComponent("drive-read")
        for dir in [first, second] {
            let nested = dir.appendingPathComponent("资料", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            for name in ["a.txt", "b 文档.txt"] {
                try Data().write(to: nested.appendingPathComponent(name))
            }
            let originalBytes = Data(dir.lastPathComponent.utf8)
            let testFile = dir.appendingPathComponent("probe.txt")
            try originalBytes.write(to: testFile)
            try change(dir)
            try waitUntil { FileManager.default.fileExists(atPath: closed.path) && pane.statusToastTextForTesting?.contains(#"\\tsclient\Shared"#) == true }
            XCTAssertEqual(try Data(contentsOf: read), originalBytes)
            XCTAssertEqual(try Data(contentsOf: testFile).prefix(8), Data("from-rdp".utf8))
            let serverPath = try XCTUnwrap(client.currentDrive())
            XCTAssertTrue(serverPath.hasPrefix("Shared:"))
            let expected = try FileManager.default.attributesOfItem(atPath: dir.path)
            let actual = try FileManager.default.attributesOfItem(atPath: String(serverPath.dropFirst(7)))
            XCTAssertEqual(expected[.systemNumber] as? NSNumber, actual[.systemNumber] as? NSNumber)
            XCTAssertEqual(expected[.systemFileNumber] as? NSNumber, actual[.systemFileNumber] as? NSNumber)
            try FileManager.default.removeItem(at: closed)
        }
        try FileManager.default.removeItem(at: removed)
        try change(nil)
        try waitUntil { FileManager.default.fileExists(atPath: removed.path) && pane.statusToastTextForTesting?.contains("已停止") == true }
        XCTAssertNil(try client.currentDrive())
        try Data().write(to: fixture.appendingPathComponent("drive-deny"))
        try change(first)
        try waitUntil { pane.statusToastTextForTesting?.contains("拒绝") == true }
        XCTAssertThrowsError(try client.currentDrive())
        XCTAssertEqual(try Data(contentsOf: fixture.appendingPathComponent("rdp-connections")), attempts)
        XCTAssertEqual(pane.runtimeID, original)
        XCTAssertTrue(pane.hasRenderedImageForTesting)
        try change(second)
        try waitUntil { FileManager.default.fileExists(atPath: closed.path) && pane.statusToastTextForTesting?.contains(#"\\tsclient\Shared"#) == true }
        try FileManager.default.removeItem(at: closed)
        try Data("restored".utf8).write(to: second.appendingPathComponent("probe.txt"))
        for tool in ["folder", "usb", "display"] {
            let button = try XCTUnwrap(lookup("Stacio.RDP.tools." + tool, root) as? NSButton)
            XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
            XCTAssertGreaterThan(button.bounds.width, 12)
            button.performClick(nil)
            let sheet = try XCTUnwrap(window.attachedSheet)
            let controls = try XCTUnwrap(sheet.contentView)
            let apply = try XCTUnwrap(lookup("Stacio.RDP.live.apply", controls) as? NSButton)
            XCTAssertFalse(apply.isEnabled)
            if tool == "usb" {
                let status = try XCTUnwrap(lookup("Stacio.RDP.live.notice", controls) as? NSTextField)
                XCTAssertTrue(status.stringValue.contains("未开放 USB"), status.stringValue)
                XCTAssertFalse(apply.title.contains("重连"))
            }
            if tool != "display" {
                sheet.contentViewController?.cancelOperation(nil)
            } else {
                let quality = try XCTUnwrap(lookup("Stacio.RDP.live.quality", controls) as? NSPopUpButton)
                quality.selectItem(at: 9)
                _ = quality.sendAction(quality.action, to: quality.target)
                XCTAssertTrue(apply.isEnabled)
                apply.performClick(nil)
            }
            let end = Date().addingTimeInterval(10)
            while Date() < end && (window.attachedSheet != nil || !pane.hasRenderedImageForTesting ||
                (tool == "display" && pane.runtimeID == original)) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            }
            XCTAssertNil(window.attachedSheet)
            XCTAssertTrue(pane.hasRenderedImageForTesting, pane.visibleTextSnapshotForTesting)
            XCTAssertEqual(pane.runtimeID == original, tool != "display")
        }
        try waitUntil { FileManager.default.fileExists(atPath: closed.path) }
        XCTAssertEqual(try Data(contentsOf: read), Data("restored".utf8))
        XCTAssertTrue(try XCTUnwrap(pane.activeRDPClient?.currentDrive()).hasSuffix(second.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: untouched), Data("unselected".utf8))
        try change(nil)
        try waitUntil { pane.statusToastTextForTesting?.contains("已停止") == true }

    }

    private func exerciseRDPFiles(in pane: GraphicsSessionPaneViewController, root: URL, drop: Bool,
                                  fullScreen: GraphicsRenderSurfaceView? = nil) throws {
        let surface = try XCTUnwrap(fullScreen ?? pane.view.subviews.compactMap { $0 as? GraphicsRenderSurfaceView }.first)
        let window = try XCTUnwrap(surface.window)
        let inputs = root.appendingPathComponent(UUID().uuidString)
        let folder = inputs.appendingPathComponent("资料")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = [inputs.appendingPathComponent("报告.txt"), inputs.appendingPathComponent("sample.bin"),
                     folder.appendingPathComponent("记录.txt")]
        let data = [Data("文件传输测试 \(drop)".utf8), Data((0..<8192).map { UInt8(truncatingIfNeeded: $0) }), Data("测试子目录".utf8)]
        var expected = ["rdp-paste-keys": Data([0x1d, 0x2f, 0xaf, 0x9d])]
        for (index, bytes) in data.enumerated() {
            try bytes.write(to: files[index])
            let stream = (index + 1) * 10
            expected["rdp-data-\(stream)"] = withUnsafeBytes(of: UInt64(bytes.count).littleEndian) { Data($0) }
            expected["rdp-data-\(stream + 1)"] = Data(bytes.prefix(5))
            expected["rdp-data-\(stream + 2)"] = Data(bytes.dropFirst(5))
        }
        for name in expected.keys { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        let urls = [files[0], files[1], folder]
        let clipboard = NSPasteboard.withUniqueName()
        let provider = surface.filePasteboardProvider
        defer { surface.filePasteboardProvider = provider; clipboard.releaseGlobally() }
        XCTAssertTrue(clipboard.writeObjects(urls as [NSURL]))
        surface.filePasteboardProvider = { clipboard }
        if drop {
            pane.simulateRegisteredFileDropForTesting(paths: urls.map(\.path), at: .zero)
        } else {
            XCTAssertTrue(window.makeFirstResponder(surface))
            func command(_ flags: NSEvent.ModifierFlags) throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                    timestamp: 1, windowNumber: window.windowNumber, context: nil, characters: "",
                    charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55))
                surface.flagsChanged(with: event)
            }
            try command(.command)
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 1, windowNumber: window.windowNumber, context: nil, characters: "v",
                charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
            XCTAssertTrue(surface.performKeyEquivalent(with: key))
            try command([])
        }
        let deadline = Date().addingTimeInterval(6)
        func missing() -> [String] {
            expected.compactMap { name, data in (try? Data(contentsOf: root.appendingPathComponent(name))) == data ? nil : name }
        }
        while Date() < deadline && !missing().isEmpty {
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
        XCTAssertEqual(missing().sorted(), [], "RDP file transfer (drop=\(drop)) \(surface.statusToastTextForTesting ?? "")")
        XCTAssertFalse(surface.statusToastTextForTesting?.contains("SSH") ?? false)
    }

    private func exerciseRDPMouse(in pane: GraphicsSessionPaneViewController, root: URL,
                                  fullScreen: GraphicsRenderSurfaceView? = nil) throws {
        let surface = try XCTUnwrap(fullScreen ?? pane.view.subviews.compactMap { $0 as? GraphicsRenderSurfaceView }.first)
        let window = try XCTUnwrap(surface.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let trace = root.appendingPathComponent("rdp-mouse")
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && (pane.remotePointerBitmapSizeForTesting == nil ||
                pane.view.subviews.contains(where: { $0 is SessionConnectionStateView && !$0.isHidden })) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(window.acceptsMouseMovedEvents)
        XCTAssertEqual(pane.remotePointerBitmapSizeForTesting, CGSize(width: 16, height: 16))
        XCTAssertGreaterThan(surface.bounds.width, 0)
        XCTAssertGreaterThan(surface.bounds.height, 0)
        let rect = surface.desktopRect
        let start = CGPoint(x: rect.minX + rect.width / 4, y: rect.minY + rect.height / 4)
        let end = CGPoint(x: rect.maxX - rect.width / 4, y: rect.maxY - rect.height / 4)
        var sequence = 0
        func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
            let pos = surface.convert(point, to: nil)
            let content = try XCTUnwrap(window.contentView)
            let hit = content.hitTest(content.superview?.convert(pos, from: nil) ?? pos)
            XCTAssertTrue(hit === surface, "Input target was \(String(describing: hit))")
            sequence += 1
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: pos, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: sequence, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1))
            // A non-key XCTest window consumes a left click for activation.
            // Route that gesture to AppKit's hit target without stealing focus.
            if !window.isKeyWindow {
                switch type {
                case .leftMouseDown: hit?.mouseDown(with: event); return
                case .leftMouseDragged: hit?.mouseDragged(with: event); return
                case .leftMouseUp: hit?.mouseUp(with: event); return
                default: break
                }
            }
            window.sendEvent(event)
        }
        func acknowledged() -> Bool {
            if let buffer = surface.layer?.contents as? IOSurface {
                guard buffer.lock(options: .readOnly, seed: nil) == KERN_SUCCESS else { return false }
                defer { buffer.unlock(options: .readOnly, seed: nil) }
                let bytes = buffer.baseAddress.assumingMemoryBound(to: UInt8.self)
                return bytes[0] > 200 && bytes[1] > 200 && bytes[2] > 200
            }
            guard let contents = surface.layer?.contents, CFGetTypeID(contents as AnyObject) == CGImage.typeID,
                  let data = (contents as! CGImage).dataProvider?.data, CFDataGetLength(data) >= 3,
                  let bytes = CFDataGetBytePtr(data) else { return false }
            return bytes[0] > 200 && bytes[1] > 200 && bytes[2] > 200
        }
        let initialAcknowledgement = acknowledged()
        try Data().write(to: trace)
        try send(.mouseMoved, start)
        XCTAssertEqual(pane.remotePointerPositionForTesting, start)
        let cursor = surface.desktopCursor
        XCTAssertEqual(cursor.image.size, CGSize(width: 16, height: 16))
        XCTAssertEqual(cursor.hotSpot, CGPoint(x: 2, y: 3))
        XCTAssertFalse(surface.layer?.sublayers?.contains { $0 is CAShapeLayer && $0.contents != nil } ?? false)
        try send(.leftMouseDown, start)
        try send(.leftMouseUp, start)
        try send(.leftMouseDown, start)
        try send(.leftMouseDragged, end)
        XCTAssertEqual(pane.remotePointerPositionForTesting, end)
        XCTAssertTrue(surface.desktopCursor === cursor)
        try send(.leftMouseUp, end)
        try send(.rightMouseDown, end)
        try send(.rightMouseUp, end)
        let receivedDeadline = Date().addingTimeInterval(3)
        func received() -> String { (try? String(contentsOf: trace, encoding: .utf8)) ?? "" }
        while Date() < receivedDeadline && acknowledged() == initialAcknowledgement {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotEqual(acknowledged(), initialAcknowledgement, "Click acknowledgement should appear on the actual desktop surface")
        let size = try XCTUnwrap(pane.renderedFrameSizeForTesting)
        func move(_ fraction: CGFloat) -> String {
            "Move { x: \(Int((size.width * fraction).rounded())), y: \(Int((size.height * fraction).rounded())) }"
        }
        let first = move(0.25)
        let last = move(0.75)
        XCTAssertEqual(received().components(separatedBy: "\n").filter { !$0.isEmpty },
                       [first, "LeftPressed", "LeftReleased", "LeftPressed", last, "LeftReleased", "RightPressed", "RightReleased"])
    }

    func testSavedDesktopsRenderAndAcceptInputThroughSSHWithoutATerminalTab() throws {
        guard let dir = ProcessInfo.processInfo.environment["STACIO_TUNNEL_FIXTURE_DIR"] else {
            throw XCTSkip("Run scripts/test-live-tunnels.py --desktop-app")
        }
        let root = URL(fileURLWithPath: dir)
        func connectionCount() throws -> Int {
            let data = try Data(contentsOf: root.appendingPathComponent("rdp-connections"))
            return data.count
        }
        let pem = try String(contentsOf: root.appendingPathComponent("rdp-cert.pem"), encoding: .utf8)
        let der = try XCTUnwrap(Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-") }.joined()))
        let expectedPin = Data(SHA256.hash(data: der))
        func waitForButton(_ id: String, in pane: GraphicsSessionPaneViewController) throws -> NSButton {
            func find(_ view: NSView) -> NSButton? {
                guard !view.isHidden else { return nil }
                if let button = view as? NSButton, button.accessibilityIdentifier() == id { return button }
                return view.subviews.lazy.compactMap(find).first
            }
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline && find(pane.view) == nil && !pane.hasRenderedImageForTesting {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            return try XCTUnwrap(find(pane.view), pane.visibleTextSnapshotForTesting)
        }
        func trustFixture(in pane: GraphicsSessionPaneViewController) throws {
            let button = try waitForButton("Stacio.RDP.certificate.trust", in: pane)
            XCTAssertFalse(pane.hasRenderedImageForTesting)
            XCTAssertNil(pane.certificatePin(host: pane.diagnostic.host, port: pane.diagnostic.port))
            button.performClick(nil)
            XCTAssertEqual(pane.certificatePin(host: pane.diagnostic.host, port: pane.diagnostic.port), expectedPin)
            XCTAssertNil(pane.certificatePin(host: "another-host", port: pane.diagnostic.port))
            XCTAssertNil(pane.certificatePin(host: pane.diagnostic.host, port: 0))
        }
        func port(_ name: String) throws -> UInt16 {
            try XCTUnwrap(UInt16(String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        let db = root.appendingPathComponent("desktop.sqlite").path
        // Simulate a server replacing its leaf between review and reconnect.
        // The new connection must stop before login and report the actual leaf.
        let wrongPin = Data(expectedPin.map { $0 ^ 0xff })
        let changed = EmbeddedRDPGraphicsSession(options: EmbeddedRDPSessionOptions(
            host: "127.0.0.1", port: try port("rdp-port"), user: "fixture", password: "fixture",
            certificatePin: wrongPin), adapterExecutablePath: "", appLog: nil)
        try changed.start()
        let changeDeadline = Date().addingTimeInterval(8)
        while Date() < changeDeadline && changed.lifecycleState == .connecting {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(changed.latestFrame)
        XCTAssertEqual(changed.certificateChallenge?.issue, .changed)
        XCTAssertEqual(changed.certificateChallenge?.sha256, expectedPin)
        changed.stop()

        let sshPort = try port("port")
        let key = root.appendingPathComponent("client").path
        let user = NSUserName()
        let gateway = try CoreBridge.createSessionRecord(databasePath: db, draft: SessionDraft(
            folderId: nil, name: "Fixture gateway", protocol: "ssh", host: "127.0.0.1",
            port: UInt32(sshPort), username: user, privateKeyPath: key, credentialId: nil, tags: [], configJson: nil
        ))
        let hostKey = try CoreBridge.probeLiveSSHHostKey(config: SshConnectionConfig(host: gateway.host,
            port: sshPort, username: user, authMethod: .privateKey(keyPath: key, passphraseRef: nil), connectTimeoutMs: 3000))
        _ = try CoreBridge.applyHostKeyDecisionInDatabase(databasePath: db, host: gateway.host, port: sshPort,
            hostKey: Array(hostKey.rawKey), decision: .trustAndSave)
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let bundle = root.appendingPathComponent("Fixture.app")
        let store = KeychainCredentialStore(backend: InMemoryKeychainBackend())
        let saver = KeychainSessionSidebarCredentialSaver(databasePath: db, keychainStore: store)
        let controller = WorkbenchWindowController(workspaceViewController: workspace,
            graphicsCredentialStore: store,
            databasePathProvider: { db }, graphicsRuntimeManager: DefaultGraphicsRuntimeManager(bundleURL: bundle),
            graphicsAdapterPathProvider: { _ in bundle.appendingPathComponent("Contents/Adapters/vnc").path })
        controller.loadWindow()
        controller.window?.orderBack(nil)
        defer { controller.window?.orderOut(nil) }
        let inspector = controller.contentSplitViewController.splitViewItems
            .compactMap { $0.viewController as? InspectorViewController }.first
        let tunnels = try XCTUnwrap(inspector?.tunnelsViewController)
        _ = tunnels.view
        for kind in ["vnc", "rdp"] {
            let desktop = try CoreBridge.createSessionRecord(databasePath: db, draft: SessionDraft(
                folderId: nil, name: "Fixture \(kind)", protocol: kind, host: "127.0.0.1", port: UInt32(try port("\(kind)-port")),
                username: "fixture", privateKeyPath: nil, credentialId: nil, tags: [],
                configJson: #"{"desktopGatewayID":"\#(gateway.id)"}"#))
            let routeID = DesktopSessionRoute.profileID(sessionID: desktop.id, databasePath: db)
            let coordinator = TunnelRuntimeCoordinator.shared
            defer { coordinator.remove(profileID: routeID) }
            try tunnels.reloadTunnelProfilesFromStore()
            XCTAssertTrue(tunnels.visibleTextSnapshot.contains("\(kind.uppercased()) · Fixture \(kind)"))
            XCTAssertTrue(tunnels.visibleTextSnapshot.contains("网关 · Fixture gateway"))
            let records = try CoreBridgeTunnelProfileStore(databasePath: db).listProfileRecords()
            let routeIndex = try XCTUnwrap(records.firstIndex(where: { $0.profile.id == routeID }))
            XCTAssertEqual(records[routeIndex].endpointSessionId, gateway.id)
            XCTAssertEqual(workspace.openTerminalPaneCount, 0)
            tunnels.performTunnelActionDirectlyForTesting(at: routeIndex)
            let portDeadline = Date().addingTimeInterval(8)
            while Date() < portDeadline && coordinator.desktopPort(profileID: routeID) == nil {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            let listeningPort = try XCTUnwrap(coordinator.desktopPort(profileID: routeID), tunnels.visibleTextSnapshot)
            XCTAssertTrue(tunnels.visibleTextSnapshot.contains("127.0.0.1:\(listeningPort)"))

            _ = try controller.openSavedSession(desktop)
            let pane = try XCTUnwrap(workspace.currentTerminalPane as? GraphicsSessionPaneViewController)
            if kind == "rdp" {
                let formDeadline = Date().addingTimeInterval(5)
                while Date() < formDeadline && controller.window?.attachedSheet == nil {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
                let form = try XCTUnwrap(controller.window?.attachedSheet?.contentView)
                func field<T: NSControl>(_ name: String, _ type: T.Type) throws -> T {
                    func find(_ view: NSView) -> T? {
                        if view.identifier?.rawValue == "Stacio.RDP.\(name)" { return view as? T }
                        return view.subviews.lazy.compactMap(find).first
                    }
                    return try XCTUnwrap(find(form))
                }
                XCTAssertEqual(try field("user", NSTextField.self).stringValue, "fixture")
                try field("options", NSButton.self).performClick(nil)
                let fit = try field("fitsWindow", NSButton.self)
                if fit.state == .on { fit.performClick(nil) }
                try field("width", NSTextField.self).stringValue = "400"
                try field("height", NSTextField.self).stringValue = "300"
                let ignore = try field("ignoreCert", NSSwitch.self)
                XCTAssertEqual(ignore.state, .off)
                let password = try field("password", NSSecureTextField.self)
                password.stringValue = "fixture"
                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: password)
                let connect = try field("connect", NSButton.self)
                XCTAssertTrue(connect.isEnabled)
                connect.performClick(nil)
                XCTAssertNil(controller.window?.attachedSheet)
                try waitForButton("Stacio.RDP.certificate.cancel", in: pane).performClick(nil)
                XCTAssertNil(pane.certificatePin(host: desktop.host, port: UInt16(desktop.port)))
                try waitForButton("Stacio.ConnectionState.retry", in: pane).performClick(nil)
                try trustFixture(in: pane)
            }
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline && !pane.hasRenderedImageForTesting {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            let rdpSize = extended ? CGSize(width: 3156, height: 2004) : CGSize(width: 400, height: 300)
            let expectedSize = kind == "vnc" ? CGSize(width: 16, height: 16) : rdpSize
            XCTAssertEqual(pane.renderedFrameSizeForTesting, expectedSize, pane.visibleTextSnapshotForTesting)
            XCTAssertEqual(workspace.openTerminalPaneCount, 1, "No SSH terminal tab should be opened")
            XCTAssertEqual(coordinator.desktopPort(profileID: routeID), listeningPort, "Desktop should reuse the globally started forward")
            let host = try XCTUnwrap(pane.view.window)
            let surface = try XCTUnwrap(pane.view.subviews.compactMap { $0 as? GraphicsRenderSurfaceView }.first)
            let fullScreen = try XCTUnwrap(lookup("Stacio.Graphics.tools.fullScreen", try XCTUnwrap(host.contentView)) as? NSButton)
            XCTAssertFalse(fullScreen.isHiddenOrHasHiddenAncestor)
            let previousID = pane.runtimeID
            let previousConnections = kind == "rdp" ? try connectionCount() : nil
            fullScreen.performClick(nil)
            defer { pane.exitDesktopFullScreen() }
            XCTAssertTrue(surface.isInFullScreenMode)
            XCTAssertTrue(surface.window?.firstResponder === surface)
            pane.simulateEmbeddedGraphicsInputForTesting(.key(scancode: 0x1e, isExtended: false, isPressed: true))
            pane.simulateEmbeddedGraphicsInputForTesting(.key(scancode: 0x1e, isExtended: false, isPressed: false))
            if kind == "rdp" {
                try exerciseRDPMouse(in: pane, root: root, fullScreen: surface)
            } else {
                let rect = surface.desktopRect
                let location = surface.convert(NSPoint(x: rect.minX + rect.width * 5 / 16, y: rect.minY + rect.height * 6 / 16), to: nil)
                let vncWindow = try XCTUnwrap(surface.window)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: vncWindow.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    if type == .leftMouseDown { surface.mouseDown(with: event) } else { surface.mouseUp(with: event) }
                }
            }
            pane.simulateEmbeddedGraphicsInputForTesting(.clipboardTextPaste(kind == "vnc" ? "stacio-desktop-fixture" : "Stacio 剪贴板"))
            let markers = ["\(kind)-key", "\(kind)-mouse", "\(kind)-clipboard"]
            let inputDeadline = Date().addingTimeInterval(5)
            func missing() -> [String] { markers.filter { !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) } }
            while Date() < inputDeadline && !missing().isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertTrue(missing().isEmpty, "Fixture did not receive: \(missing())")
            if kind == "rdp" {
                try exerciseRDPFiles(in: pane, root: root, drop: true, fullScreen: surface)
                XCTAssertEqual(try connectionCount(), previousConnections)
                let beforeReconnect = try connectionCount()
                let dropMarker = root.appendingPathComponent("rdp-drop")
                try Data().write(to: dropMarker)
                func visibleRetry(_ view: NSView) -> NSButton? {
                    if let button = view as? NSButton, button.accessibilityIdentifier() == "Stacio.ConnectionState.retry",
                       !button.isHidden { return button }
                    return view.subviews.lazy.compactMap(visibleRetry).first
                }
                let retryDeadline = Date().addingTimeInterval(5)
                while Date() < retryDeadline && visibleRetry(pane.view) == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                XCTAssertFalse(FileManager.default.fileExists(atPath: dropMarker.path), "Fixture did not disconnect")
                XCTAssertFalse(surface.isInFullScreenMode)
                XCTAssertFalse(pane.hasRenderedImageForTesting, "The disconnected pane should no longer show a live frame")
                try XCTUnwrap(visibleRetry(pane.view), pane.visibleTextSnapshotForTesting).performClick(nil)
                let renderingDeadline = Date().addingTimeInterval(10)
                while Date() < renderingDeadline && !pane.hasRenderedImageForTesting { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                XCTAssertEqual(pane.renderedFrameSizeForTesting, expectedSize, pane.visibleTextSnapshotForTesting)
                XCTAssertNil(controller.window?.attachedSheet, "Retry should reuse the submitted credentials")
                try exerciseRDPMouse(in: pane, root: root)
                XCTAssertEqual(try connectionCount(), beforeReconnect + 1)
                XCTAssertEqual(coordinator.desktopPort(profileID: routeID), listeningPort, "Dropping a desktop connection must leave the listener up")
            } else {
                pane.exitDesktopFullScreen()
                XCTAssertTrue(surface.window === host)
                XCTAssertEqual(pane.runtimeID, previousID)
            }
            workspace.closeCurrentTerminal()
            XCTAssertEqual(workspace.openTerminalPaneCount, 0)
            XCTAssertEqual(coordinator.desktopPort(profileID: routeID), listeningPort, "Closing the desktop must leave the listener up")
            var probe = records[routeIndex].profile
            probe.localPort = listeningPort
            XCTAssertThrowsError(try CoreBridge.checkTunnelLocalPortAvailable(probe)) {
                XCTAssertEqual($0 as? TunnelError, .LocalPortInUse)
            }
            if kind == "rdp" {
                // Open a newly created RDP session through the real editor, then reopen
                // it with an SSH gateway. Neither launch may require a second sheet.
                let editor = SessionSettingsViewController(existingSession: nil, selectedFolderID: nil,
                    draftFactory: SessionSidebarSessionDraftFactory(credentialSaver: saver), initialProtocol: .rdp)
                _ = editor.view
                XCTAssertEqual(editor.portValueForTesting, "3389")
                editor.setSSHValuesForTesting(.init(name: "Saved RDP", host: desktop.host,
                    port: String(desktop.port), username: "fixture", authMode: .password,
                    privateKeyPath: "", credentialSecret: "fixture", tags: ""))
                editor.setRDPAdvancedValuesForTesting(domain: "", security: "NLA", ignoreCert: false)
                var connectedDraft: SessionDraft?
                editor.onConnect = { draft, password in
                    XCTAssertNil(password)
                    connectedDraft = draft
                }
                editor.performConnectForTesting()
                let created = try CoreBridge.createSessionRecord(databasePath: db, draft: XCTUnwrap(connectedDraft))
                XCTAssertNotNil(created.credentialId)
                for viaGateway in [false, true] {
                    if viaGateway {
                        let config = #"{"rdpWidth":400,"rdpHeight":300,"rdpFitsWindow":true,"desktopGatewayID":"\#(gateway.id)"}"#
                        _ = try CoreBridge.updateSessionRecord(databasePath: db, id: created.id, update: SessionUpdate(
                            name: nil, protocol: nil, folderId: nil, host: nil, port: nil, username: nil,
                            privateKeyPath: nil, credentialId: nil, tags: nil, configJson: config))
                    }
                    _ = try controller.openSavedSession(created)
                    let savedPane = try XCTUnwrap(workspace.currentTerminalPane as? GraphicsSessionPaneViewController)
                    _ = try waitForButton("Stacio.RDP.certificate.trust", in: savedPane)
                    let beforeTrust = try connectionCount()
                    try trustFixture(in: savedPane)
                    let startDeadline = Date().addingTimeInterval(10)
                    while Date() < startDeadline && !savedPane.hasRenderedImageForTesting && controller.window?.attachedSheet == nil {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    }
                    XCTAssertNil(controller.window?.attachedSheet)
                    XCTAssertEqual(savedPane.renderedFrameSizeForTesting, expectedSize, savedPane.visibleTextSnapshotForTesting)
                    if viaGateway {
                        let layout = root.appendingPathComponent("rdp-layout")
                        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.path),
                                       "Initial pane layout must not override the configured desktop size")
                        // A normal saved session uses fit-to-window. Stay in each state past
                        // the resize debounce so transient full-screen layouts reach the wire if leaked.
                        let window = try XCTUnwrap(savedPane.view.window)
                        let button = try XCTUnwrap(lookup("Stacio.Graphics.tools.fullScreen", try XCTUnwrap(window.contentView)) as? NSButton)
                        let desktop = try XCTUnwrap(savedPane.view.subviews.compactMap { $0 as? GraphicsRenderSurfaceView }.first)
                        for _ in 0..<2 {
                            button.performClick(nil)
                            RunLoop.main.run(until: Date().addingTimeInterval(0.18))
                            XCTAssertTrue(desktop.isInFullScreenMode, savedPane.visibleTextSnapshotForTesting)
                            XCTAssertNil(try? String(contentsOf: layout, encoding: .utf8), "Full screen must keep the negotiated desktop")
                            try exerciseRDPMouse(in: savedPane, root: root, fullScreen: desktop)
                            savedPane.exitDesktopFullScreen()
                            RunLoop.main.run(until: Date().addingTimeInterval(0.18))
                            XCTAssertTrue(desktop.window === window)
                            XCTAssertNil(try? String(contentsOf: layout, encoding: .utf8), "Exiting must not renegotiate either")
                        }
                        var frame = window.frame
                        frame.size.width -= 48
                        window.setFrame(frame, display: true)
                        window.contentView?.layoutSubtreeIfNeeded()
                        let resizeDeadline = Date().addingTimeInterval(3)
                        while Date() < resizeDeadline && !FileManager.default.fileExists(atPath: layout.path) {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                        }
                        let width = Int((savedPane.view.bounds.width * window.backingScaleFactor).rounded())
                        let height = Int((savedPane.view.bounds.height * window.backingScaleFactor).rounded())
                        XCTAssertEqual(try String(contentsOf: layout, encoding: .utf8), "\(width & ~1)x\(height)")
                    }
                    if extended && !viaGateway {
                        // Exercise a quiet high-DPI desktop past the original driver timeout.
                        let until = Date().addingTimeInterval(65)
                        while Date() < until && savedPane.hasRenderedImageForTesting {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                        }
                        XCTAssertTrue(savedPane.hasRenderedImageForTesting, savedPane.visibleTextSnapshotForTesting)
                    }
                    try exerciseRDPMouse(in: savedPane, root: root)
                    if viaGateway {
                        try Data().write(to: root.appendingPathComponent("rdp-accept-layout"))
                        let window = try XCTUnwrap(savedPane.view.window)
                        var frame = window.frame
                        frame.size.width += 24
                        window.setFrame(frame, display: true)
                        window.contentView?.layoutSubtreeIfNeeded()
                        let scale = window.backingScaleFactor
                        let acceptedSize = CGSize(width: Int((savedPane.view.bounds.width * scale).rounded()) & ~1,
                                                  height: Int((savedPane.view.bounds.height * scale).rounded()))
                        let deadline = Date().addingTimeInterval(8)
                        while Date() < deadline && savedPane.renderedFrameSizeForTesting != acceptedSize {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                        }
                        XCTAssertEqual(savedPane.renderedFrameSizeForTesting, acceptedSize, savedPane.visibleTextSnapshotForTesting)
                        try exerciseRDPMouse(in: savedPane, root: root)
                    }
                    try exerciseRDPFiles(in: savedPane, root: root, drop: viaGateway)
                    XCTAssertEqual(try connectionCount(), beforeTrust + 1, "A resize must not create a second login")
                    if viaGateway {
                        try exerciseRDPTools(in: savedPane, fixture: root)
                        XCTAssertEqual(try connectionCount(), beforeTrust + 2, "Only a display profile change should reconnect")
                    }
                    workspace.closeCurrentTerminal()
                }
                func editGateway(name: String? = nil, port: UInt16? = nil) throws {
                    _ = try CoreBridge.updateSessionRecord(databasePath: db, id: gateway.id,
                        update: SessionUpdate(name: name, protocol: nil, folderId: nil, host: nil, port: port.map(UInt32.init),
                            username: nil, privateKeyPath: nil, credentialId: nil, tags: nil, configJson: nil))
                    coordinator.desktopCatalogChanged(databasePath: db)
                }
                try editGateway(name: "Renamed gateway")
                XCTAssertEqual(coordinator.desktopPort(profileID: routeID), listeningPort, "A display name edit should not interrupt traffic")
                let newPort = try port("denied-port")
                try editGateway(port: newPort)
                XCTAssertNil(coordinator.status(profileID: routeID), "Changing the gateway without changing its ID must invalidate the old forward")
                XCTAssertNoThrow(try CoreBridge.checkTunnelLocalPortAvailable(probe))
                XCTAssertTrue(tunnels.visibleTextSnapshot.contains("网关 · Renamed gateway"))
                XCTAssertTrue(tunnels.visibleTextSnapshot.contains(":\(newPort)"))
                continue
            }
            tunnels.performTunnelActionDirectlyForTesting(at: routeIndex)
            XCTAssertNil(coordinator.desktopPort(profileID: routeID))
        }
    }
}

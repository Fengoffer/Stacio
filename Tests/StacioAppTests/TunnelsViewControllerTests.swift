import AppKit
import XCTest
@testable import StacioApp
import StacioCoreBindings

@MainActor
final class TunnelsViewControllerTests: XCTestCase {
    func testTunnelsPanelRendersNativeRowsAndEmbeddedEngineSummary() {
        let controller = TunnelsViewController()
        controller.loadView()

        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            ),
            TunnelProfile(
                id: "tun_dynamic",
                kind: .dynamic,
                localHost: "127.0.0.1",
                localPort: 1080,
                remoteHost: "socks",
                remotePort: 1080
            )
        ])

        XCTAssertEqual(controller.tunnelCount, 2)
        XCTAssertEqual(controller.tableView.numberOfRows, 2)
        XCTAssertNotNil(controller.tableView.enclosingScrollView)
        XCTAssertEqual(controller.tableView.tableColumns.map(\.title), ["名称", "监听端点", "目标端点", "状态", "连接详情", "操作"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 0, row: 0), "local")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 1, row: 0), "127.0.0.1:15432")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 2, row: 0), "db.internal:5432")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 2, row: 1), "由 SOCKS 客户端指定")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "已停止")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 1), "就绪")
        XCTAssertTrue(controller.visibleTextSnapshot.contains("来源 · 未关联"))
        XCTAssertTrue(controller.visibleTextSnapshot.contains("SSH · 未绑定"))
        XCTAssertEqual(controller.tunnelTrafficTextsForTesting, ["—", "—"])
        XCTAssertEqual(controller.tunnelStatusIndicatorStyleNamesForTesting, ["stopped", "stopped"])
        XCTAssertEqual(controller.engineSummaryText, "端口转发与远程桌面")
        XCTAssertFalse(controller.visibleTextSnapshot.localizedCaseInsensitiveContains("system ssh"))
        XCTAssertFalse(controller.visibleTextSnapshot.localizedCaseInsensitiveContains("OpenSSH"))
        XCTAssertFalse(controller.visibleTextSnapshot.localizedCaseInsensitiveContains("SFTP"))
    }

    func testTunnelActionHelperUsesTheRenderedNativeSwitch() {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_rendered_action",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        let toggle = controller.tunnelActionSwitchForTesting(at: 0)
        XCTAssertEqual(toggle?.accessibilityLabel(), "启动隧道")
        XCTAssertEqual(toggle?.state, .off)
        XCTAssertTrue(toggle?.target === controller)
        let moreButton = controller.tunnelActionButtonForTesting(at: 0)
        XCTAssertEqual(moreButton?.accessibilityLabel(), "更多操作")
        XCTAssertTrue(moreButton?.target === controller)

        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_rendered_action"])
    }

    func testEmptyTunnelsPanelUsesAccessibleNativeInspectorState() {
        let controller = TunnelsViewController()
        controller.loadView()

        XCTAssertEqual(controller.tunnelCount, 0)
        XCTAssertEqual(controller.tableView.accessibilityIdentifier(), "Stacio.Tunnels.table")
        XCTAssertEqual(controller.tableView.accessibilityLabel(), "全局隧道列表")
        XCTAssertTrue(controller.visibleTextSnapshot.contains("暂无隧道"))
    }

    func testTunnelsControllerLoadsPersistedProfilesFromStore() {
        let store = RecordingTunnelProfileStore(profiles: [
            TunnelProfile(
                id: "tun_persisted",
                kind: .remote,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "0.0.0.0",
                remotePort: 19000
            )
        ])
        let controller = TunnelsViewController(profileStore: store)

        controller.loadView()

        XCTAssertEqual(store.events, ["list"])
        XCTAssertEqual(controller.tunnelCount, 1)
        XCTAssertEqual(controller.tableView.viewText(atColumn: 0, row: 0), "persisted")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 1, row: 0), "0.0.0.0:19000")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 2, row: 0), "127.0.0.1:15432")
    }

    func testTunnelProfileReloadDeduplicatesLegacyProfileIDs() {
        let controller = TunnelsViewController()
        controller.loadView()
        let first = TunnelProfile(
            id: "tun_duplicate",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )
        let duplicate = TunnelProfile(
            id: "tun_duplicate",
            kind: .remote,
            localHost: "127.0.0.1",
            localPort: 16432,
            remoteHost: "0.0.0.0",
            remotePort: 19000
        )

        controller.setTunnelProfiles([first, duplicate])

        XCTAssertEqual(controller.tunnelCount, 1)
        XCTAssertEqual(controller.tableView.viewText(atColumn: 0, row: 0), "duplicate")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 1, row: 0), "127.0.0.1:15432")
    }

    func testTunnelProfileReloadStopsRuntimeWhenProfileIsRemoved() {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_removed_runtime",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )

        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)
        controller.setTunnelProfiles([])

        XCTAssertEqual(controller.tunnelCount, 0)
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profile.id])
        XCTAssertEqual(bridge.stoppedStates, [.running])
    }

    func testTunnelProfileManagementButtonsExposeNativeIconActions() {
        let controller = TunnelsViewController()

        controller.loadView()

        XCTAssertEqual(controller.tunnelManagementActionLabels, ["新建隧道", "编辑隧道", "删除隧道"])
        XCTAssertEqual(controller.tunnelManagementActionEnabledStates, [true, false, false])
    }

    func testTunnelTableFillsViewportAndKeepsAddressesAlignedWhenSpaceAllows() throws {
        let bridge = RecordingTunnelRuntimeBridge(startError: SshRuntimeError.Transport(
            message: "SSH_REMOTE_FORWARD_FAILED: [Session(-32)] Unable to complete request for forward-listen"
        ))
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.view.appearance = NSAppearance(named: .darkAqua)
        controller.setTunnelProfiles([TunnelProfile(
            id: "layout_remote", kind: .remote, localHost: "127.0.0.1", localPort: 8088,
            remoteHost: "127.0.0.1", remotePort: 8000
        )])
        controller.performTunnelActionDirectlyForTesting(at: 0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.view
        for width: CGFloat in [318, 500, 920, 500] {
            window.setContentSize(NSSize(width: width, height: 260))
            controller.view.layoutSubtreeIfNeeded()
            controller.viewDidLayout()
            controller.view.layoutSubtreeIfNeeded()
            let table = controller.tableView
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            let total = table.tableColumns.reduce(CGFloat(0)) { $0 + $1.width }
            XCTAssertFalse(scroll.hasHorizontalScroller)
            XCTAssertEqual(total, scroll.contentView.bounds.width, accuracy: 1, "width=\(width)")
            XCTAssertGreaterThanOrEqual(table.tableColumns[5].width, 70, "action column width=\(width)")
            let menuButton = try XCTUnwrap(controller.tunnelActionButtonForTesting(at: 0))
            let buttonRect = menuButton.convert(menuButton.bounds, to: scroll.contentView)
            XCTAssertTrue(scroll.contentView.bounds.contains(buttonRect), "width=\(width), menu=\(buttonRect)")
            XCTAssertGreaterThanOrEqual(buttonRect.width, 23)
            if width >= 500 {
                var centers: [CGFloat] = []
                for column in 0...4 {
                    let cell = try XCTUnwrap(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTableCellView)
                    cell.layoutSubtreeIfNeeded()
                    let field = try XCTUnwrap(cell.textField)
                    centers.append(field.convert(field.bounds, to: table).midY)
                    if column != 3 && column != 4 {
                        XCTAssertGreaterThanOrEqual(field.frame.width + 1, field.intrinsicContentSize.width,
                                                    "column=\(column) width=\(width)")
                    }
                }
                XCTAssertLessThanOrEqual((centers.max() ?? 0) - (centers.min() ?? 0), 1)
                let detailCell = try XCTUnwrap(table.view(atColumn: 4, row: 0, makeIfNecessary: true) as? NSTableCellView)
                let detail = try XCTUnwrap(detailCell.textField)
                XCTAssertEqual(detail.alignmentRect(forFrame: detail.frame).width, detailCell.bounds.width - 12, accuracy: 1)
            }
            let diagnostic = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.fullDiagnostic") as? NSTextField)
            XCTAssertFalse(diagnostic.isHidden)
            XCTAssertEqual(diagnostic.maximumNumberOfLines, 0)
            XCTAssertTrue(diagnostic.stringValue.contains("远端监听 127.0.0.1:8000 → 本机目标 127.0.0.1:8088"))
            XCTAssertTrue(diagnostic.stringValue.contains("服务器未提供具体原因"))
            XCTAssertGreaterThan(diagnostic.frame.height, 28)
            if let directory = ProcessInfo.processInfo.environment["STACIO_TUNNEL_LAYOUT_ARTIFACT_DIR"],
               let bitmap = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("tunnel-\(Int(width)).png"))
            }
        }
    }

    func testAddTunnelButtonPresentsQuickAddPopoverWithoutOpeningFullEditor() {
        let store = RecordingTunnelProfileStore()
        let editor = RecordingTunnelProfileEditor()
        let controller = TunnelsViewController(profileStore: store, profileEditor: editor)
        controller.loadView()

        controller.performTunnelManagementActionForTesting("新建隧道")

        XCTAssertEqual(editor.events, [])
        XCTAssertEqual(store.events, ["list"])
        XCTAssertEqual(store.profiles.map(\.id), [])
        XCTAssertEqual(controller.quickAddPopoverAccessibilityIdentifierForTesting, "Stacio.Tunnels.quickAddPopover")
    }

    func testQuickAddTunnelProfileCreatesStartsAndRefreshesRows() {
        let store = RecordingTunnelProfileStore()
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = TunnelsViewController(runtimeBridge: bridge, profileStore: store)
        controller.loadView()

        controller.presentQuickAddTunnelPopoverForTesting()
        controller.performQuickAddTunnelForTesting(
            kind: .local,
            localPort: "18080",
            target: "app.internal:8080",
            remark: "API"
        )

        XCTAssertEqual(store.events, ["list", "save:tun_api", "list"])
        XCTAssertEqual(store.profiles.map(\.id), ["tun_api"])
        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_api"])
        XCTAssertEqual(bridge.startedProfiles.map(\.localPort), [18080])
        XCTAssertEqual(bridge.startedProfiles.map(\.remoteHost), ["app.internal"])
        XCTAssertEqual(bridge.startedProfiles.map(\.remotePort), [8080])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "运行中")
        XCTAssertEqual(controller.tunnelTrafficTextsForTesting, ["—"])
        XCTAssertEqual(controller.tunnelStatusIndicatorStyleNamesForTesting, ["running"])
    }

    func testQuickAddPortConflictCanSaveWithoutStartingAndKeepsSessionAttribution() {
        let store = RecordingTunnelProfileStore()
        let bridge = RecordingTunnelRuntimeBridge(portCheckError: TunnelError.LocalPortInUse)
        let presenter = RecordingTunnelLocalPortConflictPresenter(saveWithoutStarting: true)
        let endpointStore = RecordingTunnelEndpointSessionStore(rootSessions: [
            savedSession(id: "session_origin", name: "My NAS", protocol: "ssh", host: "nas.example.com", port: 22)
        ])
        let controller = TunnelsViewController(
            runtimeBridge: bridge,
            profileStore: store,
            endpointSessionStore: endpointStore,
            originSessionIDProvider: { "session_origin" },
            portConflictPresenter: presenter
        )

        controller.performQuickAddTunnelForTesting(
            kind: .local,
            localPort: "18080",
            target: "app.internal:8080",
            remark: "API"
        )

        XCTAssertEqual(store.records.map(\.sessionId), ["session_origin"])
        XCTAssertEqual(store.records.map(\.endpointSessionId), ["session_origin"])
        XCTAssertEqual(presenter.savePromptProfileIDs, ["tun_api"])
        XCTAssertTrue(presenter.blockedProfileIDs.isEmpty)
        XCTAssertTrue(bridge.startedProfiles.isEmpty)
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "已停止")
        XCTAssertTrue(controller.visibleTextSnapshot.contains("来源 · My NAS"))
        XCTAssertTrue(controller.visibleTextSnapshot.contains("SSH · My NAS"))
    }

    func testQuickAddFromDesktopPrefillsTheTargetAndGatewayAndRequiresAChoiceWhenMissing() throws {
        let desktop = savedSession(id: "desktop", name: "Desktop", protocol: "rdp", host: "2001:db8::1", port: 3389)
        let gateway = try XCTUnwrap(TunnelEndpointSession(session:
            savedSession(id: "gateway", name: "Gateway", protocol: "ssh", host: "gateway.example", port: 22)))
        for preferred in [gateway.id, "deleted-gateway"] {
            let controller = TunnelQuickAddViewController(existingProfiles: [], desktop: desktop,
                gateways: [gateway], preferredGatewayID: preferred)
            let view = controller.view
            let picker = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.gateway") as? NSPopUpButton)
            let target = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.target") as? NSTextField)
            let localPort = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.localPort") as? NSTextField)
            let create = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.create") as? NSButton)
            var submitted: TunnelProfileEditResult?
            controller.onCreate = { submitted = $0 }
            XCTAssertEqual(target.stringValue, "[2001:db8::1]:3389")
            localPort.stringValue = "13389"
            if preferred == gateway.id {
                XCTAssertEqual(picker.selectedItem?.representedObject as? String, gateway.id)
            } else {
                create.performClick(nil)
                XCTAssertNil(submitted)
                picker.selectItem(at: 1)
            }
            create.performClick(nil)
            XCTAssertEqual(submitted?.endpointSessionID, gateway.id)
            XCTAssertEqual(submitted?.profile.remotePort, 3389)
        }
    }

    func testQuickAddKeepsLocalDesktopTargetSeparateFromTheRemoteListenAddress() throws {
        let desktop = savedSession(id: "desktop", name: "Desktop", protocol: "rdp", host: "desktop.example", port: 3389)
        let gateway = try XCTUnwrap(TunnelEndpointSession(session:
            savedSession(id: "gateway", name: "Gateway", protocol: "ssh", host: "gateway.example", port: 22)))
        let controller = TunnelQuickAddViewController(existingProfiles: [], desktop: desktop,
            gateways: [gateway], preferredGatewayID: gateway.id)
        let view = controller.view
        let kind = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.kind") as? NSPopUpButton)
        let target = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.target") as? NSTextField)
        let localPort = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.localPort") as? NSTextField)
        let create = try XCTUnwrap(view.firstSubview(withIdentifier: "Stacio.Tunnels.quickAdd.create") as? NSButton)
        var submitted: TunnelProfileEditResult?
        controller.onCreate = { submitted = $0 }
        localPort.stringValue = "13389"
        func select(_ index: Int) {
            kind.selectItem(at: index)
            kind.sendAction(kind.action, to: kind.target)
        }
        XCTAssertEqual(target.stringValue, "desktop.example:3389")
        select(1)
        XCTAssertTrue(target.stringValue.isEmpty)
        create.performClick(nil)
        XCTAssertNil(submitted, "Reverse forwarding must require its own listen address")
        target.stringValue = "127.0.0.1:23389"
        select(2)
        XCTAssertFalse(target.isEnabled)
        select(0)
        XCTAssertEqual(target.stringValue, "desktop.example:3389")
        select(1)
        XCTAssertEqual(target.stringValue, "127.0.0.1:23389")
        create.performClick(nil)
        XCTAssertEqual(submitted?.endpointSessionID, gateway.id)
        XCTAssertEqual(submitted?.profile.kind, .remote)
        XCTAssertEqual(submitted?.profile.remotePort, 23389)
    }

    func testStartingTunnelWithOccupiedLocalPortShowsWarningAndDoesNotStart() {
        let bridge = RecordingTunnelRuntimeBridge(portCheckError: TunnelError.LocalPortInUse)
        let presenter = RecordingTunnelLocalPortConflictPresenter(saveWithoutStarting: false)
        let controller = TunnelsViewController(runtimeBridge: bridge, portConflictPresenter: presenter)
        controller.loadView()
        controller.setTunnelProfiles([TunnelProfile(
            id: "tun_port_conflict",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )])

        controller.performTunnelActionDirectlyForTesting(at: 0)

        XCTAssertEqual(presenter.blockedProfileIDs, ["tun_port_conflict"])
        XCTAssertTrue(bridge.startedProfiles.isEmpty)
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "已停止")
    }

    func testRemoteTunnelDoesNotRunLocalPortPreflight() {
        let bridge = RecordingTunnelRuntimeBridge(portCheckError: TunnelError.LocalPortInUse)
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([TunnelProfile(
            id: "tun_remote_no_local_bind",
            kind: .remote,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "0.0.0.0",
            remotePort: 18080
        )])

        controller.performTunnelActionDirectlyForTesting(at: 0)

        XCTAssertTrue(bridge.checkedProfiles.isEmpty)
        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_remote_no_local_bind"])
    }

    func testDesktopRouteFingerprintTracksSavedJumpsAndRejectsAnEditedDesktopBeforeAuthentication() throws {
        let db = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: db) }
        let store = CoreBridgeSessionSidebarStore(databasePath: db)
        let folder = try store.createFolder(parentID: nil, name: "Nested")
        func save(_ name: String, _ kind: String, _ port: UInt32, config: String? = nil) throws -> SessionRecord {
            try store.createSession(SessionDraft(folderId: folder.id, name: name, protocol: kind,
                host: name + ".test", port: port, username: "dev", privateKeyPath: nil,
                credentialId: nil, tags: [], configJson: config))
        }
        let jump = try save("jump", "ssh", 22)
        let gateway = try save("gateway", "ssh", 22, config: #"{"proxyJump":{"mode":"session","sessionId":"\#(jump.id)"}}"#)
        let desktop = try save("owner", "rdp", 3389, config: #"{"desktopGatewayID":"\#(gateway.id)"}"#)
        _ = try save("direct", "vnc", 5900)
        let builder = RecordingEndpointTunnelContextBuilder()
        let bridge = CoreBridgeTunnelRuntimeBridge(endpointSessionResolver: StoredTunnelEndpointSessionResolver(store: store),
            endpointContextBuilder: builder, databasePathProvider: { db })
        let records = try CoreBridgeTunnelProfileStore(databasePath: db).listProfileRecords()
        XCTAssertEqual(records.map(\.sessionId), [desktop.id])
        XCTAssertTrue(try CoreBridgeTunnelProfileStore(databasePath: db, sessionID: gateway.id).listProfileRecords().isEmpty)
        let route = try XCTUnwrap(records.first)
        let initial = try XCTUnwrap(bridge.desktopGatewayFingerprint(for: route))
        func edit(_ id: String, host: String) throws {
            _ = try store.updateSession(id: id, update: SessionUpdate(name: nil, protocol: nil, folderId: nil,
                host: host, port: nil, username: nil, privateKeyPath: nil, credentialId: nil, tags: nil, configJson: nil))
        }
        try edit(jump.id, host: "edited.test")
        XCTAssertThrowsError(try bridge.resolveDesktopContext(for: route, expectedGateway: initial))
        XCTAssertTrue(builder.configs.isEmpty)
        let updated = try XCTUnwrap(bridge.desktopGatewayFingerprint(for: route))
        _ = try bridge.resolveDesktopContext(for: route, expectedGateway: updated)
        XCTAssertEqual(builder.resolvedJumpHosts, ["edited.test"])
        try edit(desktop.id, host: "new-target.test")
        XCTAssertThrowsError(try bridge.resolveDesktopContext(for: route, expectedGateway: updated))
        XCTAssertEqual(builder.configs.count, 1)
    }

    func testDesktopNeverRedialsAChangedGatewayOrUsesAStaleAuthenticationResult() async throws {
        let profile = TunnelProfile(id: DesktopSessionRoute.profileID(sessionID: "desktop", databasePath: "/tmp/test"),
            kind: .local, localHost: "127.0.0.1", localPort: 0, remoteHost: "private.desktop", remotePort: 3389)
        let record = TunnelProfileRecord(profile: profile, sessionId: "desktop", endpointSessionId: "gateway")
        for duringAuthentication in [false, true] {
            let coordinator = TunnelRuntimeCoordinator(pollInterval: 60, retryDelay: { _ in 0.005 })
            let bridge = RetryingTunnelRuntimeBridge(failuresBeforeSuccess: duringAuthentication ? 0 : 1)
            bridge.changeGatewayDuringAuthentication = duringAuthentication
            bridge.changeGatewayOnFailure = !duringAuthentication
            _ = try coordinator.start(record: record, bridge: bridge)
            try await waitForTunnelAsync { coordinator.status(profileID: profile.id)?.state != .starting }
            XCTAssertEqual(coordinator.status(profileID: profile.id)?.state, .failed)
            XCTAssertEqual(bridge.startAttempts, duringAuthentication ? 0 : 1)
            XCTAssertEqual(bridge.resolutions, 1, "A changed route must be rejected before requesting another credential")
            XCTAssertEqual(bridge.stops, 1, "A stale listener must be retired")
            coordinator.remove(profileID: profile.id)
        }
    }

    func testTunnelRuntimeCoordinatorRetriesPastTenAttemptsAndManualStopCancelsRetry() async throws {
        let context = TunnelLiveSessionContext(
            config: SshConnectionConfig(
                host: "jump.example.com",
                port: 2222,
                username: "ops",
                authMethod: .agent,
                connectTimeoutMs: 10_000
            ),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:test"
        )
        let bridge = RetryingTunnelRuntimeBridge(failuresBeforeSuccess: 11, liveSessionContext: context)
        let coordinator = TunnelRuntimeCoordinator(pollInterval: 60, retryDelay: { _ in 0.005 })
        let profile = TunnelProfile(
            id: "tun_long_retry",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )
        let record = TunnelProfileRecord(profile: profile, sessionId: "source", endpointSessionId: "endpoint")

        let initial = try coordinator.start(record: record, bridge: bridge)
        XCTAssertEqual(initial.state, .starting)

        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(bridge.startAttempts, 12)
        XCTAssertEqual(coordinator.status(profileID: profile.id)?.state, .running)
        XCTAssertEqual(coordinator.endpointIdentity(profileID: profile.id), "ops@jump.example.com:2222")
        _ = try coordinator.stop(record: record, state: .running, bridge: bridge)
        XCTAssertNil(coordinator.status(profileID: profile.id))

        bridge.failuresBeforeSuccess = Int.max
        let pendingProfile = TunnelProfile(
            id: "tun_cancel_retry",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18081,
            remoteHost: "app.internal",
            remotePort: 8080
        )
        let pendingRecord = TunnelProfileRecord(profile: pendingProfile, sessionId: nil, endpointSessionId: nil)
        _ = try coordinator.start(record: pendingRecord, bridge: bridge)
        try await waitForTunnelAsync { coordinator.status(profileID: pendingProfile.id)?.message.hasPrefix("重连中") == true }
        let attemptsAtStop = bridge.startAttempts
        _ = try coordinator.stop(record: pendingRecord, state: .starting, bridge: bridge)
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(bridge.startAttempts, attemptsAtStop)
        XCTAssertNil(coordinator.status(profileID: pendingProfile.id))
    }

    func testTunnelRuntimeCoordinatorStopsRetryingWhenLocalPortBecomesOccupied() async throws {
        let bridge = RetryingTunnelRuntimeBridge(failuresBeforeSuccess: 1, conflictAfterRetries: true)
        let coordinator = TunnelRuntimeCoordinator(pollInterval: 60, retryDelay: { _ in 0.005 })
        let profile = TunnelProfile(
            id: "tun_retry_port_conflict",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18082,
            remoteHost: "app.internal",
            remotePort: 8080
        )
        let record = TunnelProfileRecord(profile: profile, sessionId: nil, endpointSessionId: nil)

        _ = try coordinator.start(record: record, bridge: bridge)
        try await Task.sleep(nanoseconds: 50_000_000)
        coordinator.pollNow()

        XCTAssertEqual(bridge.startAttempts, 2)
        XCTAssertEqual(coordinator.status(profileID: profile.id)?.state, .failed)
        XCTAssertTrue(coordinator.status(profileID: profile.id)?.message.contains("本地端口已被占用") == true)
        _ = try coordinator.stop(record: record, state: .failed, bridge: bridge)
    }

    func testStoppingABlockedHandshakeIgnoresItsLateResultAndCanRestart() async throws {
        let context = TunnelLiveSessionContext(config: sshConfig(), secret: .agent, expectedFingerprintSHA256: "test")
        let blocked = BlockingStartTunnelRuntimeBridge(liveSessionContext: context)
        let coordinator = TunnelRuntimeCoordinator()
        let record = TunnelProfileRecord(profile: TunnelProfile(id: "cancel-inflight", kind: .remote,
            localHost: "localhost", localPort: 8080, remoteHost: "localhost", remotePort: 8080),
            sessionId: nil, endpointSessionId: nil)
        _ = try coordinator.start(record: record, bridge: blocked)
        await fulfillment(of: [blocked.startEntered], timeout: 2)
        XCTAssertTrue(blocked.snapshotWasCapturedOnMainThread)
        XCTAssertFalse(blocked.startWasCalledOnMainThread)
        _ = try coordinator.stop(record: record, state: .starting, bridge: blocked)
        XCTAssertNil(coordinator.status(profileID: record.profile.id))
        let replacement = RecordingTunnelRuntimeBridge()
        _ = try coordinator.start(record: record, bridge: replacement)
        blocked.resumeStart()
        await fulfillment(of: [blocked.startReturned], timeout: 2)
        try await waitForTunnelAsync { coordinator.status(profileID: record.profile.id)?.state == .running }
        XCTAssertEqual(replacement.startedProfiles, [record.profile])
        _ = try coordinator.stop(record: record, state: .running, bridge: replacement)
    }

    func testMissingContextAndRejectedAuthenticationStayFailed() async throws {
        let record = TunnelProfileRecord(profile: TunnelProfile(id: "fail", kind: .remote,
            localHost: "localhost", localPort: 8080, remoteHost: "localhost", remotePort: 8080),
            sessionId: nil, endpointSessionId: nil)
        let auth = RecordingTunnelRuntimeBridge(startErrors: [SshRuntimeError.AuthFailed])
        for bridge: TunnelRuntimeBridging in [CoreBridgeTunnelRuntimeBridge(), auth] {
            let coordinator = TunnelRuntimeCoordinator(retryDelay: { _ in 0.001 })
            _ = try coordinator.start(record: record, bridge: bridge)
            try await waitForTunnelAsync { coordinator.status(profileID: record.profile.id)?.state == .failed }
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(coordinator.status(profileID: record.profile.id)?.state, .failed)
        }
        XCTAssertEqual(auth.startedProfiles.count, 1)
    }

    func testTwoListsObserveStartAndStopEvenWhenOpenedAfterStart() {
        let coordinator = TunnelRuntimeCoordinator()
        let bridge = RecordingTunnelRuntimeBridge()
        let profile = TunnelProfile(id: "shared", kind: .remote, localHost: "localhost", localPort: 8080,
                                    remoteHost: "localhost", remotePort: 8080)
        func makeList() -> TunnelsViewController {
            let list = TunnelsViewController(runtimeBridge: bridge, runtimeCoordinator: coordinator)
            list.loadView()
            list.setTunnelProfiles([profile])
            return list
        }
        let first = makeList(), second = makeList()
        first.performTunnelActionDirectlyForTesting(at: 0)
        XCTAssertTrue(waitForTunnelTestCondition { coordinator.status(profileID: profile.id)?.state == .running })
        let third = makeList()
        XCTAssertEqual([first, second, third].map(\.runningTunnelCount), [1, 1, 1])
        third.performTunnelActionDirectlyForTesting(at: 0)
        XCTAssertEqual([first, second, third].map(\.runningTunnelCount), [0, 0, 0])
        XCTAssertEqual(bridge.stoppedProfiles, [profile])
    }

    func testDuplicatingFromStaleListNeverOverwritesEditedSQLiteCopy() throws {
        let db = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: db) }
        let store = CoreBridgeTunnelProfileStore(databasePath: db.path)
        let profile = TunnelProfile(id: "original", kind: .remote, localHost: "localhost", localPort: 8080,
                                    remoteHost: "localhost", remotePort: 8080)
        try store.saveProfile(profile)
        let a = TunnelsViewController(profileStore: store), b = TunnelsViewController(profileStore: store)
        a.loadView()
        b.loadView()
        a.performTunnelContextMenuActionForTesting(row: 0, title: "创建副本")
        var edited = try XCTUnwrap(store.listProfileRecords().first { $0.profile.id == "original_copy" })
        edited.profile.localPort = 9999
        try store.saveProfileRecord(edited)
        b.performTunnelContextMenuActionForTesting(row: 0, title: "创建副本")
        let records = try store.listProfileRecords()
        XCTAssertEqual(records.map(\.profile.id), ["original", "original_copy", "original_copy_2"])
        XCTAssertEqual(records.map(\.profile.localPort), [8080, 9999, 8080])
    }

    func testQuickAddFromStaleListStartsNewRecordWithoutReplacingOriginal() throws {
        let db = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: db) }
        let store = CoreBridgeTunnelProfileStore(databasePath: db.path)
        let first = TunnelsViewController(runtimeBridge: RecordingTunnelRuntimeBridge(), profileStore: store)
        let bridge = RecordingTunnelRuntimeBridge()
        let second = TunnelsViewController(runtimeBridge: bridge, profileStore: store)
        first.loadView()
        second.loadView()
        first.performQuickAddTunnelForTesting(kind: .remote, localPort: "1234", target: "localhost:8888", remark: "API")
        second.performQuickAddTunnelForTesting(kind: .remote, localPort: "5678", target: "localhost:9999", remark: "API")
        XCTAssertEqual(try store.listProfileRecords().map(\.profile.localPort), [1234, 5678])
        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_api_2"])
    }

    func testOpenListsShareProfileCreationAndDeletion() throws {
        let db = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: db) }
        let coordinator = TunnelRuntimeCoordinator()
        func list() -> TunnelsViewController {
            TunnelsViewController(runtimeBridge: RecordingTunnelRuntimeBridge(),
                profileStore: CoreBridgeTunnelProfileStore(databasePath: db.path),
                deletionConfirmation: RecordingTunnelProfileDeletionConfirmation(shouldDelete: true),
                runtimeCoordinator: coordinator)
        }
        let a = list(), b = list()
        a.loadView()
        b.loadView()
        a.performQuickAddTunnelForTesting(kind: .remote, localPort: "1234", target: "localhost:8888", remark: "API")
        XCTAssertEqual(b.tunnelCount, 1)
        XCTAssertTrue(waitForTunnelTestCondition { coordinator.status(profileID: "tun_api")?.state == .running })
        b.performTunnelContextMenuActionForTesting(row: 0, title: "删除隧道")
        XCTAssertNil(coordinator.status(profileID: "tun_api"))
        XCTAssertEqual([a.tunnelCount, b.tunnelCount], [0, 0])
    }

    func testNonSSHCreatorIsNamedWithoutBecomingTunnelEndpoint() throws {
        let store = RecordingTunnelProfileStore()
        let sessions = RecordingTunnelEndpointSessionStore(rootSessions: [
            savedSession(id: "web", name: "控制台网页", protocol: "browser", host: "example.test", port: 443)
        ])
        let controller = TunnelsViewController(runtimeBridge: RecordingTunnelRuntimeBridge(), profileStore: store,
            endpointSessionStore: sessions, originSessionIDProvider: { "web" })
        controller.loadView()
        controller.performQuickAddTunnelForTesting(kind: .remote, localPort: "1234", target: "localhost:80", remark: "browser")
        let saved = try XCTUnwrap(store.records.first)
        XCTAssertEqual(saved.sessionId, "web")
        XCTAssertNil(saved.endpointSessionId)
        XCTAssertTrue(controller.visibleTextSnapshot.contains("来源 · 控制台网页"))
    }

    func testStaleEditorDoesNotResurrectDeletedTunnelOrRewriteUnknownCreator() throws {
        let profile = TunnelProfile(id: "edit", kind: .remote, localHost: "localhost", localPort: 8080,
                                    remoteHost: "localhost", remotePort: 8080)
        let store = RecordingTunnelProfileStore(profiles: [profile])
        let controller = TunnelsViewController(profileStore: store, profileEditor: RecordingTunnelProfileEditor(editedProfile: profile),
                                               originSessionIDProvider: { "another" })
        controller.loadView()
        controller.performTunnelContextMenuActionForTesting(row: 0, title: "编辑隧道")
        XCTAssertNil(try XCTUnwrap(store.records.first).sessionId)
        XCTAssertNil(try XCTUnwrap(store.records.first).endpointSessionId)
        try store.deleteProfile(id: profile.id)
        controller.performTunnelContextMenuActionForTesting(row: 0, title: "编辑隧道")
        XCTAssertEqual(controller.tunnelCount, 0)
        XCTAssertTrue(store.records.isEmpty)
    }

    func testMalformedJumpConfigurationNeverStartsDirectConnection() throws {
        let endpoint = savedSession(id: "ep", name: "Endpoint", protocol: "ssh", host: "target.test", port: 22)
        let relay = RecordingLiveTunnelCoreBridge(), builder = RecordingEndpointTunnelContextBuilder()
        let record = TunnelProfileRecord(profile: TunnelProfile(id: "routed", kind: .remote, localHost: "localhost",
            localPort: 1234, remoteHost: "localhost", remotePort: 5678), sessionId: nil, endpointSessionId: endpoint.id)
        for invalid in [#"{"proxyJump":{"mode":"session"}}"#, #"{"proxyJump":{"mode":"manual","port":0}}"#, "not json"] {
            let bridge = CoreBridgeTunnelRuntimeBridge(liveBridge: relay, endpointSessionResolver:
                RecordingTunnelEndpointSessionResolver(sessions: [endpoint], configLoader: { _, _ in invalid }),
                endpointContextBuilder: builder)
            XCTAssertThrowsError(try bridge.start(record: record)) {
                XCTAssertEqual($0 as? SSHProxyJumpConfigError, .invalidSavedConfiguration)
            }
        }
        XCTAssertTrue(builder.configs.isEmpty)
        XCTAssertTrue(relay.startedProfiles.isEmpty)
        XCTAssertEqual(try SSHProxyJumpConfigCodec.validatedSelection(from: #"{"proxyJump":{"mode":"disabled"}}"#), .disabled)
    }

    func testQuickAddDynamicTunnelIgnoresTargetAndStartsSocksForward() {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()

        controller.performQuickAddTunnelForTesting(
            kind: .dynamic,
            localPort: "1080",
            target: "",
            remark: "SOCKS"
        )

        XCTAssertEqual(bridge.startedProfiles.map(\.kind), [.dynamic])
        XCTAssertEqual(bridge.startedProfiles.map(\.localHost), ["127.0.0.1"])
        XCTAssertEqual(bridge.startedProfiles.map(\.localPort), [1080])
        XCTAssertEqual(bridge.startedProfiles.map(\.remoteHost), ["socks"])
        XCTAssertEqual(bridge.startedProfiles.map(\.remotePort), [1080])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 0, row: 0), "socks")
    }

    func testEditTunnelProfileOffersOnlySSHandSCPSessionsAsEndpointSources() {
        let profile = TunnelProfile(
            id: "tun_edit_endpoint_sources",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )
        let sessionStore = RecordingTunnelEndpointSessionStore(
            rootSessions: [
                savedSession(id: "session_ssh", name: "生产 SSH", protocol: "ssh", host: "jump.example.com", port: 22),
                savedSession(id: "session_telnet", name: "老路由", protocol: "telnet", host: "router.example.com", port: 23),
                savedSession(id: "session_scp", name: "文件入口", protocol: "scp", host: "files.example.com", port: 2222),
                savedSession(id: "session_ftp", name: "FTP", protocol: "ftp", host: "ftp.example.com", port: 21)
            ]
        )
        let editor = RecordingTunnelProfileEditor(editedProfile: profile)
        let controller = TunnelsViewController(
            profileStore: RecordingTunnelProfileStore(profiles: [profile]),
            profileEditor: editor,
            endpointSessionStore: sessionStore
        )
        controller.loadView()

        controller.selectTunnelRowsForTesting(IndexSet(integer: 0))
        controller.performTunnelManagementActionForTesting("编辑隧道")

        XCTAssertEqual(sessionStore.events, ["folders", "sessions:nil"])
        XCTAssertEqual(editor.events, ["edit:tun_edit_endpoint_sources:1"])
        XCTAssertEqual(editor.endpointSessionTitles, [["生产 SSH - ops@jump.example.com:22", "文件入口 - ops@files.example.com:2222"]])
    }

    func testEditTunnelProfilePersistsSelectedEndpointSessionReference() {
        let profile = TunnelProfile(
            id: "tun_edit_endpoint",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "jump.example.com",
            remotePort: 22
        )
        let store = RecordingTunnelProfileStore(profiles: [profile])
        let editor = RecordingTunnelProfileEditor(
            editedProfile: profile,
            endpointSessionID: "session_ssh"
        )
        let controller = TunnelsViewController(profileStore: store, profileEditor: editor)
        controller.loadView()

        controller.selectTunnelRowsForTesting(IndexSet(integer: 0))
        controller.performTunnelManagementActionForTesting("编辑隧道")

        XCTAssertEqual(store.records.map(\.profile.id), ["tun_edit_endpoint"])
        XCTAssertEqual(store.records.map(\.endpointSessionId), ["session_ssh"])
    }

    func testTunnelProfileEditorSheetUsesWideNativeGridLayout() throws {
        let controller = TunnelProfileEditorViewController(
            existingRecord: nil,
            existingProfiles: [],
            endpointSessions: [
                try XCTUnwrap(TunnelEndpointSession(session: savedSession(
                    id: "session_ssh",
                    name: "生产 SSH",
                    protocol: "ssh",
                    host: "jump.example.com",
                    port: 22
                )))
            ]
        )
        controller.loadView()
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertEqual(controller.view.accessibilityIdentifier(), "Stacio.Tunnels.editorSheet")
        XCTAssertNil(controller.view.firstSubview(ofType: NSImageView.self))

        let hint = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.editorHint") as? NSTextField)
        XCTAssertGreaterThanOrEqual(hint.frame.height, 28)
        XCTAssertLessThanOrEqual(hint.frame.maxY, controller.view.bounds.maxY)

        let grid = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.editorGrid") as? NSGridView)
        let localHostField = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.localHost") as? NSTextField)
        let remoteHostField = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.remoteHost") as? NSTextField)
        let saveButton = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.save") as? NSButton)
        let cancelButton = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.cancel") as? NSButton)

        XCTAssertGreaterThanOrEqual(controller.view.frame.width, 540)
        XCTAssertGreaterThanOrEqual(grid.frame.width, 500)
        XCTAssertGreaterThanOrEqual(localHostField.frame.width, 340)
        XCTAssertEqual(localHostField.frame.width, remoteHostField.frame.width, accuracy: 1)
        let cancelFrame = controller.view.convert(cancelButton.bounds, from: cancelButton)
        let saveFrame = controller.view.convert(saveButton.bounds, from: saveButton)
        XCTAssertGreaterThan(saveFrame.midX, cancelFrame.midX)
        XCTAssertGreaterThanOrEqual(saveFrame.minY, 16)
        XCTAssertLessThanOrEqual(saveFrame.maxX, controller.view.bounds.maxX - 16)
    }

    func testTunnelProfileEditorKeepsForwardTargetSeparateFromSSHEndpoint() throws {
        let record = TunnelProfileRecord(
            profile: TunnelProfile(
                id: "tun_remote_target",
                kind: .remote,
                localHost: "127.0.0.1",
                localPort: 9000,
                remoteHost: "127.0.0.1",
                remotePort: 8000
            ),
            sessionId: nil,
            endpointSessionId: "session_ssh"
        )
        let controller = TunnelProfileEditorViewController(
            existingRecord: record,
            existingProfiles: [],
            endpointSessions: [
                try XCTUnwrap(TunnelEndpointSession(session: savedSession(
                    id: "session_ssh",
                    name: "生产 SSH",
                    protocol: "ssh",
                    host: "jump.example.com",
                    port: 22
                )))
            ]
        )
        controller.loadView()

        let remoteHostField = try XCTUnwrap(
            controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.remoteHost") as? NSTextField
        )
        let remotePortField = try XCTUnwrap(
            controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.remotePort") as? NSTextField
        )

        XCTAssertEqual(remoteHostField.stringValue, "127.0.0.1")
        XCTAssertEqual(remotePortField.stringValue, "8000")

        var saved: TunnelProfileEditResult?
        controller.onSave = { saved = $0 }
        let save = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.save") as? NSButton)
        save.performClick(nil)
        XCTAssertEqual(saved?.endpointSessionID, "session_ssh")
        XCTAssertEqual(saved?.profile.remotePort, 8000)
        let popup = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.endpointSession") as? NSPopUpButton)
        popup.selectItem(at: 0) // Explicitly use the current SSH session.
        save.performClick(nil)
        XCTAssertNil(saved?.endpointSessionID)
        XCTAssertEqual(saved?.profile.remoteHost, "127.0.0.1")
        XCTAssertEqual(saved?.profile.remotePort, 8000)
    }

    func testEditingUnboundTunnelDoesNotSilentlyBindFirstSavedSSHServer() throws {
        let profile = TunnelProfile(id: "unbound", kind: .remote, localHost: "127.0.0.1", localPort: 8088,
                                    remoteHost: "127.0.0.1", remotePort: 8000)
        let controller = TunnelProfileEditorViewController(
            existingRecord: TunnelProfileRecord(profile: profile, sessionId: nil, endpointSessionId: nil),
            existingProfiles: [profile],
            endpointSessions: [try XCTUnwrap(TunnelEndpointSession(session: savedSession(
                id: "other", name: "其他 SSH", protocol: "ssh", host: "other.example.com", port: 22
            )))]
        )
        controller.loadView()
        var saved: TunnelProfileEditResult?
        controller.onSave = { saved = $0 }
        let save = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.save") as? NSButton)
        save.performClick(nil)
        XCTAssertNotNil(saved)
        XCTAssertNil(saved?.endpointSessionID)
        XCTAssertEqual(saved?.profile, profile)
    }

    func testDynamicTunnelProfileEditorHidesRemoteTargetAndWarnsForNonLocalBind() throws {
        let controller = TunnelProfileEditorViewController(
            existingRecord: TunnelProfileRecord(
                profile: TunnelProfile(
                    id: "tun_dynamic_editor",
                    kind: .dynamic,
                    localHost: "127.0.0.1",
                    localPort: 1080,
                    remoteHost: "",
                    remotePort: 1
                ),
                sessionId: nil,
                endpointSessionId: nil
            ),
            existingProfiles: [],
            endpointSessions: [
                try XCTUnwrap(TunnelEndpointSession(session: savedSession(
                    id: "session_ssh",
                    name: "生产 SSH",
                    protocol: "ssh",
                    host: "jump.example.com",
                    port: 22
                )))
            ]
        )
        controller.loadView()

        let remoteHostField = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.remoteHost") as? NSTextField)
        let remotePortField = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.remotePort") as? NSTextField)
        let endpointPopup = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.endpointSession") as? NSPopUpButton)
        let localHostField = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.localHost") as? NSTextField)
        let bindWarningLabel = try XCTUnwrap(controller.view.firstSubview(withIdentifier: "Stacio.Tunnels.bindWarning") as? NSTextField)

        XCTAssertTrue(remoteHostField.isHidden)
        XCTAssertTrue(remotePortField.isHidden)
        XCTAssertTrue(endpointPopup.isEnabled)
        XCTAssertTrue(bindWarningLabel.isHidden)

        localHostField.stringValue = "0.0.0.0"
        _ = localHostField.target?.perform(localHostField.action, with: localHostField)

        XCTAssertFalse(bindWarningLabel.isHidden)
        XCTAssertTrue(bindWarningLabel.stringValue.contains("SOCKS5 代理可能暴露给局域网"))
    }

    func testTunnelEndpointSessionAppliesSavedSessionEndpointWithoutSecrets() throws {
        let session = savedSession(
            id: "session_ssh",
            name: "堡垒机",
            protocol: "ssh",
            host: "jump.example.com",
            port: 2222,
            credentialID: "secret-ref-password"
        )
        let endpoint = try XCTUnwrap(TunnelEndpointSession(session: session))
        let profile = endpoint.applyEndpoint(
            to: TunnelProfile(
                id: "tun_from_session",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 18080,
                remoteHost: "old.example.com",
                remotePort: 8080
            )
        )

        XCTAssertEqual(profile.remoteHost, "jump.example.com")
        XCTAssertEqual(profile.remotePort, 2222)
        XCTAssertFalse(String(describing: profile).contains("secret-ref-password"))
    }

    func testEditSelectedTunnelProfileSavesReplacementAndRefreshesRows() {
        let existing = TunnelProfile(
            id: "tun_edit",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )
        let edited = TunnelProfile(
            id: "tun_edit",
            kind: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1080,
            remoteHost: "socks",
            remotePort: 1080
        )
        let store = RecordingTunnelProfileStore(profiles: [existing])
        let editor = RecordingTunnelProfileEditor(editedProfile: edited)
        let controller = TunnelsViewController(profileStore: store, profileEditor: editor)
        controller.loadView()

        controller.selectTunnelRowsForTesting(IndexSet(integer: 0))
        controller.performTunnelManagementActionForTesting("编辑隧道")

        XCTAssertEqual(editor.events, ["edit:tun_edit:1"])
        XCTAssertEqual(store.events, ["list", "list", "save:tun_edit", "list"])
        XCTAssertEqual(store.profiles.map(\.kind), [.dynamic])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 0, row: 0), "edit")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 1, row: 0), "127.0.0.1:1080")
    }

    func testDeleteSelectedTunnelProfileRemovesPersistedProfileAndRefreshesRows() {
        let first = TunnelProfile(
            id: "tun_keep",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )
        let second = TunnelProfile(
            id: "tun_delete",
            kind: .remote,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "0.0.0.0",
            remotePort: 19000
        )
        let store = RecordingTunnelProfileStore(profiles: [first, second])
        let confirmation = RecordingTunnelProfileDeletionConfirmation(shouldDelete: true)
        let controller = TunnelsViewController(
            profileStore: store,
            deletionConfirmation: confirmation
        )
        controller.loadView()

        controller.selectTunnelRowsForTesting(IndexSet(integer: 1))
        controller.performTunnelManagementActionForTesting("删除隧道")

        XCTAssertEqual(confirmation.events, ["delete:tun_delete"])
        XCTAssertEqual(store.events, ["list", "delete:tun_delete", "list"])
        XCTAssertEqual(controller.tunnelCount, 1)
        XCTAssertEqual(controller.tableView.viewText(atColumn: 2, row: 0), "app.internal:8080")
    }

    func testDeletingRunningTunnelStopsRuntimeBeforeRemovingProfile() {
        let bridge = RecordingTunnelRuntimeBridge()
        let confirmation = RecordingTunnelProfileDeletionConfirmation(shouldDelete: true)
        let controller = TunnelsViewController(
            runtimeBridge: bridge,
            deletionConfirmation: confirmation
        )
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_delete_running",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )
        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)

        controller.selectTunnelRowsForTesting(IndexSet(integer: 0))
        controller.performTunnelManagementActionForTesting("删除隧道")

        XCTAssertEqual(confirmation.events, ["delete:tun_delete_running"])
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), ["tun_delete_running"])
        XCTAssertEqual(bridge.stoppedStates, [.running])
        XCTAssertEqual(controller.tunnelCount, 0)
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
    }

    func testDeletingRunningTunnelRejectsMismatchedStopStatusWithoutRemovingProfile() {
        let profile = TunnelProfile(
            id: "tun_delete_running_mismatch",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )
        let store = RecordingTunnelProfileStore(profiles: [profile])
        let bridge = RecordingTunnelRuntimeBridge(
            stopStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_old",
                    state: .stopped,
                    message: "stale stop"
                )
            ]
        )
        let confirmation = RecordingTunnelProfileDeletionConfirmation(shouldDelete: true)
        let controller = TunnelsViewController(
            runtimeBridge: bridge,
            profileStore: store,
            deletionConfirmation: confirmation
        )
        controller.loadView()

        controller.performTunnelActionForTesting(at: 0)
        controller.selectTunnelRowsForTesting(IndexSet(integer: 0))
        controller.performTunnelManagementActionForTesting("删除隧道")

        XCTAssertEqual(confirmation.events, ["delete:tun_delete_running_mismatch"])
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), ["tun_delete_running_mismatch"])
        XCTAssertEqual(store.events, ["list"])
        XCTAssertEqual(store.profiles.map(\.id), ["tun_delete_running_mismatch"])
        XCTAssertEqual(controller.tunnelCount, 1)
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "隧道状态不匹配：tun_old")
    }

    func testTunnelActionsStartAndStopThroughBridge() throws {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_local",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )

        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)
        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_local"])
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), ["tun_local"])
        XCTAssertEqual(bridge.stoppedStates, [.running])
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.start])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "已停止")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "已停止")
    }

    func testTunnelStatusIndicatorTracksRuntimeStateAndTraffic() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            startStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .starting,
                    message: "starting"
                )
            ],
            polledStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .running,
                    message: "running accepted=1 active=1 client_to_remote_bytes=1258291 remote_to_client_bytes=3565158"
                ),
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .failed,
                    message: "SSH 隧道失败"
                )
            ]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        XCTAssertEqual(controller.tunnelStatusIndicatorStyleNamesForTesting, ["stopped"])

        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "启动中")
        XCTAssertEqual(controller.tunnelStatusIndicatorStyleNamesForTesting, ["connecting"])

        controller.pollTunnelsForTesting()

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "运行中")
        XCTAssertEqual(controller.tunnelTrafficTextsForTesting, ["↑ 1.2 MB  ↓ 3.4 MB"])
        XCTAssertEqual(controller.tunnelStatusIndicatorStyleNamesForTesting, ["running"])

        controller.pollTunnelsForTesting()

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(controller.tunnelStatusIndicatorStyleNamesForTesting, ["failed"])
    }

    func testTunnelTrafficParserKeepsFirstValueWhenRuntimeDetailContainsDuplicateFields() {
        let bridge = RecordingTunnelRuntimeBridge(
            polledStatuses: [TunnelRuntimeStatus(
                profileId: "tun_duplicate_traffic",
                state: .running,
                message: "running client_to_remote_bytes=1024 client_to_remote_bytes=bad remote_to_client_bytes=2048 remote_to_client_bytes=bad"
            )]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([TunnelProfile(
            id: "tun_duplicate_traffic",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )])

        controller.performTunnelActionForTesting(at: 0)
        controller.pollTunnelsForTesting()

        XCTAssertEqual(controller.tunnelTrafficTextsForTesting, ["↑ 1.0 KB  ↓ 2.0 KB"])
    }

    func testTunnelFailureCodeIsPresentedAsChineseDiagnostic() {
        let bridge = RecordingTunnelRuntimeBridge(
            startStatuses: [TunnelRuntimeStatus(
                profileId: "tun_code",
                state: .failed,
                message: "TUNNEL_SSH_FAILED"
            )]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_code",
                kind: .remote,
                localHost: "127.0.0.1",
                localPort: 8000,
                remoteHost: "127.0.0.1",
                remotePort: 8000
            )
        ])

        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(
            controller.tableView.viewText(atColumn: 4, row: 0),
            "SSH 隧道启动失败，请检查会话认证、主机密钥和网络连接"
        )
        XCTAssertFalse(controller.visibleTextSnapshot.contains("TUNNEL_SSH_FAILED"))
    }

    func testTunnelProfileReloadPreservesRunningRuntimeStateForActiveProfile() throws {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_reload_running",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )

        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)
        controller.setTunnelProfiles([profile])

        XCTAssertEqual(controller.runningTunnelCount, 1)
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.stop])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "运行中")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "运行中")
    }

    func testTunnelProfileReloadDropsRunningRuntimeStateWhenActiveProfileConfigurationChanges() throws {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_reload_changed",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )
        let changedProfile = TunnelProfile(
            id: "tun_reload_changed",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 16432,
            remoteHost: "db.internal",
            remotePort: 5432
        )

        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)
        controller.setTunnelProfiles([changedProfile])

        XCTAssertEqual(controller.runningTunnelCount, 0)
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.start])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 1, row: 0), "127.0.0.1:16432")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "已停止")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "就绪")
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profile.id])
        XCTAssertEqual(bridge.stoppedStates, [.running])
    }

    func testTunnelProfileReloadRetainsOldRuntimeWhenStopFails() {
        let bridge = RecordingTunnelRuntimeBridge(stopErrors: [SshRuntimeError.Transport(message: "连接仍在使用")])
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let oldProfile = TunnelProfile(
            id: "tun_reload_stop_failed",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )
        let changedProfile = TunnelProfile(
            id: oldProfile.id,
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 16432,
            remoteHost: oldProfile.remoteHost,
            remotePort: oldProfile.remotePort
        )

        controller.setTunnelProfiles([oldProfile])
        controller.performTunnelActionForTesting(at: 0)
        controller.setTunnelProfiles([changedProfile])

        XCTAssertEqual(controller.tunnelCount, 1)
        XCTAssertEqual(controller.tableView.viewText(atColumn: 1, row: 0), "127.0.0.1:15432")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertTrue((controller.tableView.viewText(atColumn: 4, row: 0) ?? "").contains("停止旧隧道失败"))
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [oldProfile.id])
    }

    func testTunnelProfileReloadRetainsOldRuntimeWhenStopStatusMismatches() {
        let bridge = RecordingTunnelRuntimeBridge(stopStatuses: [TunnelRuntimeStatus(
            profileId: "unexpected",
            state: .stopped,
            message: "stopped"
        )])
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let oldProfile = TunnelProfile(
            id: "tun_reload_stop_mismatch",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )
        let changedProfile = TunnelProfile(
            id: oldProfile.id,
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 16432,
            remoteHost: oldProfile.remoteHost,
            remotePort: oldProfile.remotePort
        )

        controller.setTunnelProfiles([oldProfile])
        controller.performTunnelActionForTesting(at: 0)
        controller.setTunnelProfiles([changedProfile])

        XCTAssertEqual(controller.tableView.viewText(atColumn: 1, row: 0), "127.0.0.1:15432")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertTrue((controller.tableView.viewText(atColumn: 4, row: 0) ?? "").contains("状态不匹配"))
    }

    func testRunningTunnelPollRefreshesLiveStatusAndStopsPollingAfterFailure() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            polledStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .running,
                    message: "running accepted=1 active=1 client_to_remote_bytes=12 remote_to_client_bytes=8"
                ),
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .failed,
                    message: "SSH 隧道失败"
                )
            ]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        controller.performTunnelActionForTesting(at: 0)
        controller.pollTunnelsForTesting()

        XCTAssertEqual(bridge.polledProfileIDs, ["tun_local"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "运行中")
        XCTAssertEqual(
            controller.tableView.viewText(atColumn: 4, row: 0),
            "运行中，接入 1，活跃 1，上行 12 字节，下行 8 字节"
        )

        controller.pollTunnelsForTesting()
        controller.pollTunnelsForTesting()

        XCTAssertEqual(bridge.polledProfileIDs, ["tun_local", "tun_local"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "SSH 隧道失败")
    }

    func testRunningTunnelPollSchedulesAutomaticReconnectAfterDisconnect() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            polledStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .starting,
                    message: "reconnecting attempt=1 max_attempts=10 last_error=SSH 隧道失败"
                )
            ]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        controller.performTunnelActionForTesting(at: 0)
        controller.pollTunnelsForTesting()

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "启动中")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "重连中…（第1次）")

        XCTAssertTrue(waitForTunnelTestCondition {
            bridge.startedProfiles.map(\.id) == ["tun_local", "tun_local"] &&
                controller.tableView.viewText(atColumn: 3, row: 0) == "运行中" &&
                controller.tableView.viewText(atColumn: 4, row: 0) == "运行中"
        })

        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_local", "tun_local"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "运行中")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "运行中")
    }

    func testManualTunnelStopCancelsPendingAutomaticReconnect() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            polledStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .starting,
                    message: "reconnecting attempt=1 max_attempts=10 last_error=SSH 隧道失败"
                )
            ]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        controller.performTunnelActionForTesting(at: 0)
        controller.pollTunnelsForTesting()
        controller.performTunnelActionForTesting(at: 0)

        XCTAssertFalse(waitForTunnelTestCondition(timeout: 0.15) {
            bridge.startedProfiles.count > 1
        })

        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_local"])
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), ["tun_local"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "已停止")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "已停止")
    }

    func testAutomaticTunnelReconnectStopsAfterConfiguredMaximumAttempts() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            startErrors: [
                nil,
                TunnelRuntimeBridgeError(message: "first reconnect failed")
            ],
            polledStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_local",
                    state: .starting,
                    message: "reconnecting attempt=1 max_attempts=1 last_error=SSH 隧道失败"
                )
            ]
        )
        let controller = TunnelsViewController(
            runtimeBridge: bridge,
            maxAutomaticReconnectAttempts: 1
        )
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        controller.performTunnelActionForTesting(at: 0)
        controller.pollTunnelsForTesting()
        XCTAssertTrue(waitForTunnelTestCondition {
            bridge.startedProfiles.map(\.id) == ["tun_local", "tun_local"] &&
                controller.tableView.viewText(atColumn: 3, row: 0) == "失败" &&
                controller.tableView.viewText(atColumn: 4, row: 0) == "已断开，自动重连超过 1 次。"
        })

        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_local", "tun_local"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "已断开，自动重连超过 1 次。")
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.start])
    }

    func testRunningTunnelPollIgnoresStaleStatusForDifferentProfile() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            polledStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_old",
                    state: .failed,
                    message: "旧隧道失败不应覆盖当前隧道"
                )
            ]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        controller.performTunnelActionForTesting(at: 0)
        controller.pollTunnelsForTesting()

        XCTAssertEqual(bridge.polledProfileIDs, ["tun_local"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "运行中")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "运行中")
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.stop])
    }

    func testTunnelStartRejectsMismatchedProfileStatus() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            startStatuses: [
                TunnelRuntimeStatus(
                    profileId: "tun_old",
                    state: .running,
                    message: "stale runtime should not attach"
                )
            ]
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfiles([
            TunnelProfile(
                id: "tun_local",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 15432,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        ])

        controller.performTunnelActionForTesting(at: 0)
        controller.pollTunnelsForTesting()

        XCTAssertEqual(bridge.startedProfiles.map(\.id), ["tun_local"])
        XCTAssertEqual(bridge.polledProfileIDs, [])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "隧道状态不匹配：tun_old")
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.start])
    }

    func testTunnelContextMenuCopiesSSHForwardCommands() throws {
        let sessionStore = RecordingTunnelEndpointSessionStore(
            rootSessions: [
                savedSession(id: "session_ssh", name: "生产 SSH", protocol: "ssh", host: "jump.example.com", port: 22)
            ]
        )
        let controller = TunnelsViewController(endpointSessionStore: sessionStore)
        controller.loadView()
        controller.setTunnelProfileRecords([
            TunnelProfileRecord(
                profile: TunnelProfile(
                    id: "tun_local",
                    kind: .local,
                    localHost: "127.0.0.1",
                    localPort: 18080,
                    remoteHost: "app.internal",
                    remotePort: 8080
                ),
                sessionId: nil,
                endpointSessionId: "session_ssh"
            ),
            TunnelProfileRecord(
                profile: TunnelProfile(
                    id: "tun_dynamic",
                    kind: .dynamic,
                    localHost: "127.0.0.1",
                    localPort: 1080,
                    remoteHost: "socks",
                    remotePort: 1080
                ),
                sessionId: nil,
                endpointSessionId: nil
            ),
            TunnelProfileRecord(
                profile: TunnelProfile(
                    id: "tun_remote",
                    kind: .remote,
                    localHost: "127.0.0.1",
                    localPort: 15432,
                    remoteHost: "0.0.0.0",
                    remotePort: 19000
                ),
                sessionId: nil,
                endpointSessionId: "session_ssh"
            )
        ])

        XCTAssertEqual(
            controller.tunnelContextMenuTitlesForTesting(row: 0),
            ["启动隧道", "", "编辑隧道", "创建副本", "", "复制 SSH 隧道命令", "", "删除隧道"]
        )

        NSPasteboard.general.clearContents()
        controller.performTunnelContextMenuActionForTesting(row: 0, title: "复制 SSH 隧道命令")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "ssh -L 18080:app.internal:8080 ops@jump.example.com")

        NSPasteboard.general.clearContents()
        controller.performTunnelContextMenuActionForTesting(row: 1, title: "复制 SSH 隧道命令")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "ssh -D 1080 user@host")

        NSPasteboard.general.clearContents()
        controller.performTunnelContextMenuActionForTesting(row: 2, title: "复制 SSH 隧道命令")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "ssh -R 19000:127.0.0.1:15432 ops@jump.example.com")
    }

    func testTunnelContextMenuActionsUseTheSelectedRowAndRealOperations() throws {
        let profile = TunnelProfile(
            id: "tun_context_actions",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )
        let edited = TunnelProfile(
            id: profile.id,
            kind: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1080,
            remoteHost: "socks",
            remotePort: 1080
        )
        let bridge = RecordingTunnelRuntimeBridge()
        let editor = RecordingTunnelProfileEditor(editedProfile: edited)
        let confirmation = RecordingTunnelProfileDeletionConfirmation(shouldDelete: true)
        let controller = TunnelsViewController(
            runtimeBridge: bridge,
            profileEditor: editor,
            deletionConfirmation: confirmation
        )
        controller.loadView()
        controller.setTunnelProfiles([profile])

        XCTAssertEqual(controller.tunnelContextMenuTitlesForTesting(row: 0), ["启动隧道", "", "编辑隧道", "创建副本", "", "复制 SSH 隧道命令", "", "删除隧道"])
        controller.performTunnelContextMenuActionForTesting(row: 0, title: "启动隧道")
        XCTAssertEqual(bridge.startedProfiles.map(\.id), [profile.id])
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.stop])

        XCTAssertEqual(controller.tunnelContextMenuTitlesForTesting(row: 0).first, "停止隧道")
        controller.performTunnelContextMenuActionForTesting(row: 0, title: "停止隧道")
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profile.id])

        XCTAssertEqual(
            controller.tunnelMoreActionsMenuTitlesForTesting(row: 0),
            ["编辑隧道", "创建副本", "", "复制 SSH 隧道命令", "", "删除隧道"]
        )

        controller.performTunnelContextMenuActionForTesting(row: 0, title: "编辑隧道")
        XCTAssertEqual(editor.events, ["edit:\(profile.id):1"])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 0, row: 0), "context actions")

        controller.performTunnelContextMenuActionForTesting(row: 0, title: "删除隧道")
        XCTAssertEqual(confirmation.events, ["delete:\(profile.id)"])
        XCTAssertEqual(controller.tunnelCount, 0)
    }

    func testDuplicateTunnelPreservesCreatorAndEndpointAndStaysStopped() {
        let profile = TunnelProfile(
            id: "tun_source_tunnel",
            kind: .remote,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "0.0.0.0",
            remotePort: 19000
        )
        let original = TunnelProfileRecord(
            profile: profile,
            sessionId: "creator-session",
            endpointSessionId: "ssh-endpoint"
        )
        let store = RecordingTunnelProfileStore(profiles: [profile])
        store.records = [original]
        let controller = TunnelsViewController(profileStore: store)
        controller.loadView()

        controller.performTunnelContextMenuActionForTesting(row: 0, title: "创建副本")

        XCTAssertEqual(store.records.map(\.profile.id), [profile.id, "tun_source_tunnel_copy"])
        XCTAssertEqual(store.records[1].sessionId, "creator-session")
        XCTAssertEqual(store.records[1].endpointSessionId, "ssh-endpoint")
        XCTAssertEqual(controller.tunnelCount, 2)
        XCTAssertEqual(controller.tunnelActionLabels, [L10n.Tunnels.start, L10n.Tunnels.start])
        XCTAssertEqual(controller.tableView.viewText(atColumn: 0, row: 1), "source tunnel copy")
    }

    func testTunnelStartFailureShowsRedactedDiagnostic() {
        let bridge = RecordingTunnelRuntimeBridge(startError: TunnelRuntimeBridgeError(message: "credential secret-ref failed at /Users/me/.ssh/id_ed25519"))
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_fail",
            kind: .remote,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )

        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "[已隐藏凭据] 失败位置 [已隐藏路径]")
        XCTAssertFalse(controller.visibleTextSnapshot.contains("secret-ref"))
        XCTAssertFalse(controller.visibleTextSnapshot.contains("/Users/me/.ssh/id_ed25519"))
    }

    func testTunnelStartFailureRedactsBearerCredentialValues() {
        let bridge = RecordingTunnelRuntimeBridge(
            startError: TunnelRuntimeBridgeError(message: "Authentication failed Authorization: Bearer sk-live-1234567890")
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_bearer_fail",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "db.internal",
            remotePort: 5432
        )

        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(
            controller.tableView.viewText(atColumn: 4, row: 0),
            "认证失败 Authorization: Bearer [已隐藏凭据]"
        )
        XCTAssertFalse(controller.visibleTextSnapshot.contains("sk-live-1234567890"))
    }

    func testDefaultTunnelBridgeRequiresLiveSessionContextBeforeStart() {
        let bridge = CoreBridgeTunnelRuntimeBridge()
        let profile = TunnelProfile(
            id: "tun_no_context",
            kind: .remote,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "app.internal",
            remotePort: 8080
        )

        let status = try? bridge.start(profile: profile)

        XCTAssertEqual(status?.profileId, "tun_no_context")
        XCTAssertEqual(status?.state, .failed)
        XCTAssertEqual(status?.message, "missing_live_session_context")
    }

    func testTunnelStartWithoutCurrentSSHContextShowsActionableChineseDiagnostic() {
        let bridge = CoreBridgeTunnelRuntimeBridge(liveBridge: RecordingLiveTunnelCoreBridge())
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        let profile = TunnelProfile(
            id: "tun_no_context_ui",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "db.internal",
            remotePort: 5432
        )

        controller.setTunnelProfiles([profile])
        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(
            controller.tableView.viewText(atColumn: 4, row: 0),
            "请在隧道设置中选择已保存的 SSH 会话，或先打开一个 SSH 会话。"
        )
        XCTAssertFalse(controller.visibleTextSnapshot.contains("missing_live_session_context"))
        XCTAssertFalse(controller.visibleTextSnapshot.localizedCaseInsensitiveContains("SFTP"))
    }

    func testCoreTunnelBridgeStartsLiveRuntimeWhenSessionContextIsAvailable() throws {
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let context = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:test"
        )
        let bridge = CoreBridgeTunnelRuntimeBridge(
            liveSessionContextProvider: { context },
            liveBridge: liveBridge
        )
        let profile = TunnelProfile(
            id: "tun_live_context",
            kind: .local,
            localHost: "127.0.0.1",
            localPort: 18080,
            remoteHost: "db.internal",
            remotePort: 5432
        )

        let status = try bridge.start(profile: profile)

        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), ["tun_live_context"])
        XCTAssertEqual(liveBridge.startedConfigs.map(\.host), ["example.com"])
        XCTAssertEqual(liveBridge.expectedFingerprints, ["SHA256:test"])
    }

    func testCoreTunnelBridgeBuildsLiveContextFromSavedEndpointSessionWhenCurrentContextIsMissing() throws {
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let contextBuilder = RecordingEndpointTunnelContextBuilder(
            context: TunnelLiveSessionContext(
                config: sshConfig(),
                secret: .agent,
                expectedFingerprintSHA256: "SHA256:endpoint"
            )
        )
        let resolver = RecordingTunnelEndpointSessionResolver(
            sessions: [
                savedSession(
                    id: "session_scp",
                    name: "文件入口",
                    protocol: "scp",
                    host: "jump.example.com",
                    port: 2222,
                    credentialID: "password-ref"
                )
            ]
        )
        let bridge = CoreBridgeTunnelRuntimeBridge(
            liveSessionContextProvider: {
                TunnelLiveSessionContext(
                    config: SshConnectionConfig(
                        host: "current.example.com",
                        port: 22,
                        username: "deploy",
                        authMethod: .agent,
                        connectTimeoutMs: 10_000
                    ),
                    secret: .agent,
                    expectedFingerprintSHA256: "SHA256:current"
                )
            },
            liveBridge: liveBridge,
            endpointSessionResolver: resolver,
            endpointContextBuilder: contextBuilder,
            databasePathProvider: { "/tmp/Stacio-test.sqlite" }
        )
        let record = TunnelProfileRecord(
            profile: TunnelProfile(
                id: "tun_endpoint",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 18080,
                remoteHost: "db.internal",
                remotePort: 5432
            ),
            sessionId: nil,
            endpointSessionId: "session_scp"
        )

        let status = try bridge.start(record: record)

        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(resolver.resolvedSessionIDs, ["session_scp"])
        XCTAssertEqual(contextBuilder.configs.map(\.host), ["jump.example.com"])
        XCTAssertEqual(contextBuilder.configs.map(\.port), [2222])
        XCTAssertEqual(contextBuilder.configs.map(\.username), ["ops"])
        XCTAssertEqual(contextBuilder.configs.map(\.authMethod), [.privateKey(keyPath: "/Users/me/.ssh/id_ed25519", passphraseRef: "password-ref")])
        XCTAssertEqual(contextBuilder.databasePaths, ["/tmp/Stacio-test.sqlite"])
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), ["tun_endpoint"])
        XCTAssertEqual(liveBridge.startedConfigs.map(\.host), ["example.com"])
        XCTAssertEqual(liveBridge.expectedFingerprints, ["SHA256:endpoint"])
    }

    func testTunnelStartWithMissingSavedEndpointSessionShowsChineseDiagnostic() {
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let resolver = RecordingTunnelEndpointSessionResolver(sessions: [])
        let bridge = CoreBridgeTunnelRuntimeBridge(
            liveBridge: liveBridge,
            endpointSessionResolver: resolver,
            endpointContextBuilder: RecordingEndpointTunnelContextBuilder(),
            databasePathProvider: { "/tmp/Stacio-test.sqlite" }
        )
        let controller = TunnelsViewController(runtimeBridge: bridge)
        controller.loadView()
        controller.setTunnelProfileRecords([
            TunnelProfileRecord(
                profile: TunnelProfile(
                    id: "tun_missing_endpoint",
                    kind: .local,
                    localHost: "127.0.0.1",
                    localPort: 18080,
                    remoteHost: "db.internal",
                    remotePort: 5432
                ),
                sessionId: nil,
                endpointSessionId: "missing-session"
            )
        ])

        controller.performTunnelActionForTesting(at: 0)

        XCTAssertEqual(controller.tableView.viewText(atColumn: 3, row: 0), "失败")
        XCTAssertEqual(controller.tableView.viewText(atColumn: 4, row: 0), "找不到隧道绑定的 SSH/SCP 会话，请重新选择会话端点。")
        XCTAssertFalse(controller.visibleTextSnapshot.contains("missing-session"))
        XCTAssertFalse(controller.visibleTextSnapshot.localizedCaseInsensitiveContains("secret"))
    }

    func testCoreTunnelBridgeStartsDynamicSocksRuntimeWithLiveSessionContext() throws {
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let context = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:test"
        )
        let bridge = CoreBridgeTunnelRuntimeBridge(
            liveSessionContextProvider: { context },
            liveBridge: liveBridge
        )
        let profile = TunnelProfile(
            id: "tun_dynamic_context",
            kind: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1080,
            remoteHost: "socks",
            remotePort: 1080
        )

        let status = try bridge.start(profile: profile)

        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), ["tun_dynamic_context"])
        XCTAssertEqual(liveBridge.startedProfiles.map(\.kind), [.dynamic])
    }

    func testCoreTunnelBridgeStartsDynamicSocksRuntimeThroughCurrentProxyJumpRoute() throws {
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let proxyJump = SshProxyJumpRuntimeConfig(
            jumpConfig: SshConnectionConfig(
                host: "bastion.example.com",
                port: 22,
                username: "jump-user",
                authMethod: .agent,
                connectTimeoutMs: 10_000
            ),
            jumpSecret: .agent,
            jumpExpectedFingerprintSha256: "SHA256:jump",
            targetExpectedFingerprintSha256: "SHA256:target"
        )
        let context = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:target",
            proxyJump: proxyJump
        )
        let bridge = CoreBridgeTunnelRuntimeBridge(
            liveSessionContextProvider: { context },
            liveBridge: liveBridge
        )
        let profile = TunnelProfile(
            id: "tun_dynamic_proxy_jump",
            kind: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1081,
            remoteHost: "socks",
            remotePort: 1081
        )

        let status = try bridge.start(profile: profile)

        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), ["tun_dynamic_proxy_jump"])
        XCTAssertEqual(liveBridge.startedProxyJumps.map(\.jumpConfig.host), ["bastion.example.com"])
        XCTAssertEqual(liveBridge.startedConfigs.map(\.host), [sshConfig().host])
        XCTAssertEqual(liveBridge.expectedFingerprints, [])
    }

    func testCoreTunnelBridgeStartsRemoteForwardRuntimeWithLiveSessionContext() throws {
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let context = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:test"
        )
        let bridge = CoreBridgeTunnelRuntimeBridge(
            liveSessionContextProvider: { context },
            liveBridge: liveBridge
        )
        let profile = TunnelProfile(
            id: "tun_remote_context",
            kind: .remote,
            localHost: "127.0.0.1",
            localPort: 15432,
            remoteHost: "0.0.0.0",
            remotePort: 19000
        )

        let status = try bridge.start(profile: profile)

        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), ["tun_remote_context"])
        XCTAssertEqual(liveBridge.startedProfiles.map(\.kind), [.remote])
        XCTAssertEqual(liveBridge.startedProfiles.map(\.localPort), [15432])
        XCTAssertEqual(liveBridge.startedProfiles.map(\.remotePort), [19000])
    }

    func testRemoteNetworkBrowserStartsDynamicTunnelAndUsesSocksProxy() throws {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()

        XCTAssertEqual(bridge.startedProfiles.map(\.kind), [.dynamic])
        XCTAssertEqual(bridge.startedProfiles.map(\.localHost), ["127.0.0.1"])
        XCTAssertEqual(bridge.startedProfiles.map(\.localPort), [18080])
        XCTAssertEqual(bridge.startedProfiles.map(\.remoteHost), ["socks"])
        XCTAssertEqual(controller.browserPaneViewControllerForTesting?.proxyConfigurationCountForTesting, 1)
        XCTAssertEqual(controller.browserPaneViewControllerForTesting?.proxyMatchDomainsForTesting, ["."])
        XCTAssertEqual(controller.browserPaneViewControllerForTesting?.proxyAllowsFailoverForTesting, false)
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("127.0.0.1:18080"))
    }

    func testRemoteNetworkBrowserShowsConnectionStateWhileAsyncProxyStarts() throws {
        let context = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:test"
        )
        let bridge = BlockingStartTunnelRuntimeBridge(liveSessionContext: context)
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal"))
        )

        controller.loadView()
        wait(for: [bridge.startEntered], timeout: 1)

        let browser = try XCTUnwrap(controller.browserPaneViewControllerForTesting)
        let overlay = try XCTUnwrap(
            browser.view.firstSubview(withIdentifier: "Stacio.Browser.stateOverlay")
        )
        let message = try XCTUnwrap(
            browser.view.firstSubview(withIdentifier: "Stacio.Browser.stateMessage") as? NSTextField
        )
        XCTAssertEqual(controller.tunnelStatusTextForTesting, "正在建立 SSH 远端浏览通道...")
        XCTAssertEqual(browser.statusTextForTesting, "正在建立 SSH 远端浏览通道...")
        XCTAssertEqual(browser.proxyConfigurationCountForTesting, 0)
        XCTAssertNil(browser.webView.url)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertEqual(message.stringValue, "正在建立 SSH 远端浏览通道...")
        XCTAssertTrue(bridge.snapshotWasCapturedOnMainThread)
        XCTAssertFalse(bridge.startWasCalledOnMainThread)
        XCTAssertEqual(bridge.receivedLiveSessionContext?.config.host, context.config.host)

        bridge.resumeStart()
        wait(for: [bridge.startReturned], timeout: 1)
    }

    func testRemoteNetworkBrowserStopsDynamicTunnelOnCleanup() throws {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let profileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        XCTAssertTrue(profileID.hasPrefix("remote_browser_18080_"))
        controller.stopRemoteBrowserProxy()
        controller.stopRemoteBrowserProxy()

        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profileID])
        XCTAssertEqual(bridge.stoppedStates, [.running])
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("已停止"))
    }

    func testRemoteNetworkBrowserKeepsProxyHandleWhenStopFailsSoCleanupCanRetry() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            stopErrors: [
                TunnelRuntimeBridgeError(message: "temporary close failure"),
                nil
            ]
        )
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let profileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        XCTAssertTrue(profileID.hasPrefix("remote_browser_18080_"))
        controller.stopRemoteBrowserProxy()
        controller.stopRemoteBrowserProxy()

        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profileID, profileID])
        XCTAssertEqual(bridge.stoppedStates, [.running, .running])
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("已停止"))
    }

    func testRemoteNetworkBrowserKeepsProxyHandleWhenStopReturnsMismatchedStatusSoCleanupCanRetry() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            stopStatuses: [
                TunnelRuntimeStatus(
                    profileId: "remote_browser_old",
                    state: .stopped,
                    message: "stale stopped"
                ),
                TunnelRuntimeStatus(
                    profileId: matchingTunnelProfileIDToken,
                    state: .stopped,
                    message: "stopped"
                )
            ]
        )
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let profileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        XCTAssertTrue(profileID.hasPrefix("remote_browser_18080_"))
        controller.stopRemoteBrowserProxy()
        controller.stopRemoteBrowserProxy()

        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profileID, profileID])
        XCTAssertEqual(bridge.stoppedStates, [.running, .running])
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("已停止"))
    }

    func testRemoteNetworkBrowserStopsExistingProxyBeforeReloadingView() throws {
        let bridge = RecordingTunnelRuntimeBridge()
        var ports: [UInt16] = [18080, 18081]
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { ports.removeFirst() },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let firstProfileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        controller.loadView()
        let secondProfileID = try XCTUnwrap(bridge.startedProfiles.last?.id)

        XCTAssertTrue(firstProfileID.hasPrefix("remote_browser_18080_"))
        XCTAssertTrue(secondProfileID.hasPrefix("remote_browser_18081_"))
        XCTAssertEqual(bridge.startedProfiles.map(\.id), [firstProfileID, secondProfileID])
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [firstProfileID])
        XCTAssertEqual(bridge.stoppedStates, [.running])
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("127.0.0.1:18081"))
    }

    func testRemoteNetworkBrowserDoesNotReplaceProxyWhenExistingProxyStopFails() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            stopErrors: [
                TunnelRuntimeBridgeError(message: "temporary close failure"),
                nil
            ]
        )
        var ports: [UInt16] = [18080, 18081]
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { ports.removeFirst() },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let firstProfileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        let existingBrowser = try XCTUnwrap(controller.browserPaneViewControllerForTesting)
        controller.loadView()

        XCTAssertEqual(bridge.startedProfiles.map(\.id), [firstProfileID])
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [firstProfileID])
        XCTAssertTrue(controller.browserPaneViewControllerForTesting === existingBrowser)
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("停止失败"))

        controller.loadView()
        let secondProfileID = try XCTUnwrap(bridge.startedProfiles.last?.id)

        XCTAssertEqual(
            bridge.startedProfiles.map(\.id),
            [firstProfileID, secondProfileID]
        )
        XCTAssertEqual(
            bridge.stoppedProfiles.map(\.id),
            [firstProfileID, firstProfileID]
        )
        XCTAssertTrue(secondProfileID.hasPrefix("remote_browser_18081_"))
        XCTAssertFalse(controller.browserPaneViewControllerForTesting === existingBrowser)
    }

    func testRemoteNetworkBrowserRetiresOldBrowserPaneWhenReloadingView() throws {
        let bridge = RecordingTunnelRuntimeBridge()
        var ports: [UInt16] = [18080, 18081]
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { ports.removeFirst() },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let oldBrowser = try XCTUnwrap(controller.browserPaneViewControllerForTesting)
        oldBrowser.loadAddressForTesting("grafana.internal:3000/dashboard")
        XCTAssertEqual(oldBrowser.navigationActionsForTesting, ["load:https://grafana.internal:3000/dashboard"])

        controller.loadView()
        oldBrowser.reloadPage()
        oldBrowser.goBackPage()
        oldBrowser.goForwardPage()
        oldBrowser.loadAddressForTesting("apple.com/design")
        oldBrowser.webView(oldBrowser.webView, didFinish: nil)
        oldBrowser.webView(oldBrowser.webView, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))

        XCTAssertEqual(oldBrowser.navigationActionsForTesting, ["load:https://grafana.internal:3000/dashboard"])
        XCTAssertEqual(oldBrowser.currentURLStringForTesting, "https://grafana.internal:3000/dashboard")
        XCTAssertEqual(oldBrowser.statusTextForTesting, "正在载入：https://grafana.internal:3000/dashboard")
        XCTAssertFalse(controller.browserPaneViewControllerForTesting === oldBrowser)
    }

    func testRemoteNetworkBrowserDoesNotLoadInitialURLWhenProxyStartFails() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            startError: TunnelRuntimeBridgeError(message: "proxy unavailable")
        )
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()

        let browser = try XCTUnwrap(controller.browserPaneViewControllerForTesting)
        XCTAssertEqual(browser.proxyConfigurationCountForTesting, 0)
        XCTAssertNil(browser.webView.url)
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("启动失败"))
    }

    func testRemoteNetworkBrowserStopsStartedProxyWhenPollingFails() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            startStatuses: [
                TunnelRuntimeStatus(
                    profileId: matchingTunnelProfileIDToken,
                    state: .starting,
                    message: "starting"
                )
            ],
            pollErrors: [TunnelRuntimeBridgeError(message: "poll unavailable")]
        )
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let profileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        XCTAssertTrue(profileID.hasPrefix("remote_browser_18080_"))

        let browser = try XCTUnwrap(controller.browserPaneViewControllerForTesting)
        XCTAssertEqual(bridge.polledProfileIDs, [profileID])
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profileID])
        XCTAssertEqual(bridge.stoppedStates, [.starting])
        XCTAssertEqual(browser.proxyConfigurationCountForTesting, 0)
        XCTAssertNil(browser.webView.url)
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("启动失败"))
    }

    func testRemoteNetworkBrowserRejectsMismatchedProxyStartStatusWithoutLoadingInitialURL() throws {
        let bridge = RecordingTunnelRuntimeBridge(
            startStatuses: [
                TunnelRuntimeStatus(
                    profileId: "remote_browser_old",
                    state: .running,
                    message: "stale running"
                )
            ]
        )
        let controller = RemoteNetworkBrowserViewController(
            runtimeBridge: bridge,
            localPortProvider: { 18080 },
            initialURL: try XCTUnwrap(URL(string: "http://app.internal")),
            startsProxyAsynchronously: false
        )

        controller.loadView()
        let profileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        XCTAssertTrue(profileID.hasPrefix("remote_browser_18080_"))
        controller.stopRemoteBrowserProxy()

        let browser = try XCTUnwrap(controller.browserPaneViewControllerForTesting)
        XCTAssertEqual(bridge.startedProfiles.map(\.id), [profileID])
        XCTAssertEqual(browser.proxyConfigurationCountForTesting, 0)
        XCTAssertNil(browser.webView.url)
        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profileID])
        XCTAssertEqual(bridge.stoppedStates, [.running])
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("状态不匹配"))
        XCTAssertTrue(controller.tunnelStatusTextForTesting.contains("remote_browser_old"))
    }

    func testInspectorTunnelsTabHostsTunnelsController() {
        let controller = InspectorViewController(transferHistoryStore: NoOpSCPTransferHistoryStore())
        controller.loadView()
        controller.selectTunnelsTab()

        XCTAssertNotNil(controller.tunnelsViewController)
        XCTAssertEqual(controller.sectionLabelsForTesting, ["文件", "隧道", "浏览器", "诊断", "宏", "历史命令", "AI"])
        XCTAssertEqual(controller.selectedTabLabel, "隧道")
        XCTAssertTrue(controller.selectedContentViewControllerForTesting === controller.tunnelsViewController)
    }

    func testInspectorBrowserTabHostsRemoteNetworkBrowserController() {
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = InspectorViewController(
            transferHistoryStore: NoOpSCPTransferHistoryStore(),
            remoteBrowserRuntimeBridge: bridge,
            remoteBrowserLocalPortProvider: { 18081 },
            remoteBrowserStartsProxyAsynchronously: false
        )
        controller.loadView()
        controller.selectBrowserTab()

        XCTAssertNotNil(controller.remoteBrowserViewController)
        XCTAssertEqual(controller.selectedTabLabel, "浏览器")
        XCTAssertTrue(controller.selectedContentViewControllerForTesting === controller.remoteBrowserViewController)
        XCTAssertEqual(bridge.startedProfiles.map(\.kind), [.dynamic])
        XCTAssertEqual(bridge.startedProfiles.map(\.localPort), [18081])
    }

    func testInspectorBrowserProxyReloadsWhenCurrentTerminalContextChanges() throws {
        var currentContext = TunnelLiveSessionContext(
            config: SshConnectionConfig(
                host: "first.example.com",
                port: 22,
                username: "deploy",
                authMethod: .agent,
                connectTimeoutMs: 10_000
            ),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:first"
        )
        let liveBridge = RecordingLiveTunnelCoreBridge()
        var ports: [UInt16] = [18083, 18084]
        let controller = InspectorViewController(
            transferHistoryStore: NoOpSCPTransferHistoryStore(),
            tunnelLiveSessionContextProvider: { currentContext },
            tunnelLiveBridge: liveBridge,
            remoteBrowserLocalPortProvider: { ports.removeFirst() },
            remoteBrowserStartsProxyAsynchronously: false
        )
        controller.loadView()
        controller.selectBrowserTab()
        let firstProfileID = try XCTUnwrap(liveBridge.startedProfiles.first?.id)

        currentContext = TunnelLiveSessionContext(
            config: SshConnectionConfig(
                host: "second.example.com",
                port: 22,
                username: "deploy",
                authMethod: .agent,
                connectTimeoutMs: 10_000
            ),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:second"
        )
        controller.refreshCurrentTerminalContextPanels()
        let secondProfileID = try XCTUnwrap(liveBridge.startedProfiles.last?.id)

        XCTAssertEqual(liveBridge.startedConfigs.map(\.host), ["first.example.com", "second.example.com"])
        XCTAssertTrue(firstProfileID.hasPrefix("remote_browser_18083_"))
        XCTAssertTrue(secondProfileID.hasPrefix("remote_browser_18084_"))
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), [firstProfileID, secondProfileID])
        XCTAssertEqual(liveBridge.expectedFingerprints, ["SHA256:first", "SHA256:second"])
    }

    func testInspectorDefersBrowserProxyReloadUntilBrowserBecomesVisible() throws {
        var currentContext = TunnelLiveSessionContext(
            config: SshConnectionConfig(
                host: "first.example.com",
                port: 22,
                username: "deploy",
                authMethod: .agent,
                connectTimeoutMs: 10_000
            ),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:first"
        )
        let liveBridge = RecordingLiveTunnelCoreBridge()
        var ports: [UInt16] = [18085, 18086]
        let controller = InspectorViewController(
            transferHistoryStore: NoOpSCPTransferHistoryStore(),
            tunnelLiveSessionContextProvider: { currentContext },
            tunnelLiveBridge: liveBridge,
            remoteBrowserLocalPortProvider: { ports.removeFirst() },
            remoteBrowserStartsProxyAsynchronously: false
        )
        controller.loadView()
        controller.selectBrowserTab()
        let firstProfileID = try XCTUnwrap(liveBridge.startedProfiles.first?.id)
        controller.selectDiagnosticsTab()

        currentContext = TunnelLiveSessionContext(
            config: SshConnectionConfig(
                host: "second.example.com",
                port: 22,
                username: "deploy",
                authMethod: .agent,
                connectTimeoutMs: 10_000
            ),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:second"
        )
        controller.refreshCurrentTerminalContextPanels()

        XCTAssertEqual(liveBridge.startedConfigs.map(\.host), ["first.example.com"])

        controller.selectBrowserTab()
        let secondProfileID = try XCTUnwrap(liveBridge.startedProfiles.last?.id)

        XCTAssertEqual(liveBridge.startedConfigs.map(\.host), ["first.example.com", "second.example.com"])
        XCTAssertTrue(firstProfileID.hasPrefix("remote_browser_18085_"))
        XCTAssertTrue(secondProfileID.hasPrefix("remote_browser_18086_"))
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), [firstProfileID, secondProfileID])
    }

    func testDisconnectingRuntimeStopsRemoteBrowserProxyTunnel() throws {
        let context = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:runtime"
        )
        let bridge = RecordingTunnelRuntimeBridge()
        let controller = InspectorViewController(
            transferHistoryStore: NoOpSCPTransferHistoryStore(),
            tunnelLiveSessionContextProvider: { context },
            remoteBrowserRuntimeBridge: bridge,
            remoteBrowserLocalPortProvider: { 18082 },
            remoteBrowserStartsProxyAsynchronously: false,
            remoteFilesBridge: NoOpRemoteFilesBridge()
        )
        let binding = InspectorViewController.RemoteFilesBinding(
            runtimeID: "runtime-target",
            context: context,
            remotePath: "/srv/app"
        )
        controller.loadView()
        try controller.selectFilesTabAndLoadCurrentDirectory(binding: binding)
        controller.selectBrowserTab()
        let profileID = try XCTUnwrap(bridge.startedProfiles.first?.id)
        XCTAssertTrue(profileID.hasPrefix("remote_browser_18082_"))

        XCTAssertEqual(bridge.startedProfiles.map(\.id), [profileID])

        XCTAssertTrue(controller.disconnectFilesBindingIfNeeded(runtimeID: "runtime-target"))

        XCTAssertEqual(bridge.stoppedProfiles.map(\.id), [profileID])
        XCTAssertEqual(bridge.stoppedStates, [.running])
        XCTAssertTrue(controller.remoteBrowserViewController?.tunnelStatusTextForTesting.contains("已停止") == true)
    }

    func testInspectorPassesTunnelLiveSessionContextProviderToTunnelsController() throws {
        let context = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:test"
        )
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let controller = InspectorViewController(
            transferHistoryStore: NoOpSCPTransferHistoryStore(),
            tunnelLiveSessionContextProvider: { context },
            tunnelLiveBridge: liveBridge
        )
        controller.loadView()

        let status = try controller.tunnelsViewControllerForTesting.startForTesting(
            profile: TunnelProfile(
                id: "tun_context_from_inspector",
                kind: .local,
                localHost: "127.0.0.1",
                localPort: 18080,
                remoteHost: "db.internal",
                remotePort: 5432
            )
        )

        XCTAssertEqual(status.state, .running)
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), ["tun_context_from_inspector"])
    }

    func testInspectorTunnelsRuntimeStartsFromInjectedEndpointSessionWhenNoCurrentContextExists() throws {
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let contextBuilder = RecordingEndpointTunnelContextBuilder(
            context: TunnelLiveSessionContext(
                config: sshConfig(),
                secret: .agent,
                expectedFingerprintSHA256: "SHA256:endpoint"
            )
        )
        let resolver = RecordingTunnelEndpointSessionResolver(
            sessions: [
                savedSession(
                    id: "session_scp",
                    name: "文件入口",
                    protocol: "scp",
                    host: "jump.example.com",
                    port: 2222,
                    credentialID: "password-ref"
                )
            ]
        )
        let controller = InspectorViewController(
            transferHistoryStore: NoOpSCPTransferHistoryStore(),
            tunnelProfileStore: RecordingTunnelProfileStore(),
            tunnelLiveBridge: liveBridge,
            tunnelEndpointSessionResolver: resolver,
            tunnelEndpointContextBuilder: contextBuilder,
            databasePathProvider: { "/tmp/Stacio-test.sqlite" }
        )
        controller.loadView()
        controller.selectTunnelsTab()
        controller.tunnelsViewControllerForTesting.setTunnelProfileRecords([
            TunnelProfileRecord(
                profile: TunnelProfile(
                    id: "tun_endpoint_from_inspector",
                    kind: .local,
                    localHost: "127.0.0.1",
                    localPort: 18080,
                    remoteHost: "db.internal",
                    remotePort: 5432
                ),
                sessionId: nil,
                endpointSessionId: "session_scp"
            )
        ])

        controller.tunnelsViewControllerForTesting.performTunnelActionForTesting(at: 0)

        XCTAssertTrue(waitForTunnelTestCondition { controller.tunnelsViewControllerForTesting.tableView.viewText(atColumn: 3, row: 0) == "运行中" })
        XCTAssertEqual(resolver.resolvedSessionIDs, ["session_scp"])
        XCTAssertEqual(contextBuilder.configs.map(\.host), ["jump.example.com"])
        XCTAssertEqual(liveBridge.startedProfiles.map(\.id), ["tun_endpoint_from_inspector"])
        XCTAssertEqual(liveBridge.expectedFingerprints, ["SHA256:endpoint"])
    }

    func testSavedTunnelEndpointRestoresTimeoutAndProxyJumpWithoutOpenTerminal() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let endpointSession = try CoreBridge.createSessionRecord(
            databasePath: databaseURL.path,
            draft: SessionDraft(
                folderId: nil,
                name: "Tunnel endpoint",
                protocol: "ssh",
                host: "jump.example.com",
                port: 2222,
                username: "ops",
                privateKeyPath: nil,
                credentialId: nil,
                tags: [],
                configJson: #"{"connectTimeoutMs":45000,"proxyJump":{"mode":"session","sessionId":"jump"}}"#
            )
        )
        let liveBridge = RecordingLiveTunnelCoreBridge()
        let contextBuilder = RecordingEndpointTunnelContextBuilder()
        let runtimeBridge = CoreBridgeTunnelRuntimeBridge(
            liveBridge: liveBridge,
            endpointSessionResolver: RecordingTunnelEndpointSessionResolver(sessions: [endpointSession,
                savedSession(id: "jump", name: "Jump", protocol: "ssh", host: "bastion.test", port: 22)
            ], configLoader: { try CoreBridge.getSessionConfigJSON(databasePath: $1, id: $0) }),
            endpointContextBuilder: contextBuilder,
            databasePathProvider: { databaseURL.path }
        )

        _ = try runtimeBridge.start(
            record: TunnelProfileRecord(
                profile: TunnelProfile(
                    id: "tun_saved_timeout",
                    kind: .local,
                    localHost: "127.0.0.1",
                    localPort: 18080,
                    remoteHost: "db.internal",
                    remotePort: 5432
                ),
                sessionId: nil,
                endpointSessionId: endpointSession.id
            )
        )

        XCTAssertEqual(contextBuilder.configs.map(\.connectTimeoutMs), [45_000])
        XCTAssertEqual(contextBuilder.selections, [.session(id: "jump")])
        XCTAssertEqual(contextBuilder.resolvedJumpHosts, ["bastion.test"])
    }
}

private final class RecordingTunnelProfileStore: TunnelProfileStoring {
    var profiles: [TunnelProfile]
    var records: [TunnelProfileRecord]
    var events: [String] = []

    init(profiles: [TunnelProfile] = []) {
        self.profiles = profiles
        self.records = profiles.map { profile in
            TunnelProfileRecord(profile: profile, sessionId: nil, endpointSessionId: nil)
        }
    }

    func listProfiles() throws -> [TunnelProfile] {
        events.append("list")
        return profiles
    }

    func listProfileRecords() throws -> [TunnelProfileRecord] {
        events.append("list")
        return records
    }

    func saveProfile(_ profile: TunnelProfile) throws {
        events.append("save:\(profile.id)")
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        let record = TunnelProfileRecord(profile: profile, sessionId: nil, endpointSessionId: nil)
        if let index = records.firstIndex(where: { $0.profile.id == profile.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
    }

    func insertProfileRecordIfAbsent(_ record: TunnelProfileRecord) throws -> Bool {
        guard !records.contains(where: { $0.profile.id == record.profile.id }) else { return false }
        try saveProfileRecord(record)
        return true
    }

    func saveProfileRecord(_ record: TunnelProfileRecord) throws {
        events.append("save:\(record.profile.id)")
        if let index = records.firstIndex(where: { $0.profile.id == record.profile.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        if let index = profiles.firstIndex(where: { $0.id == record.profile.id }) {
            profiles[index] = record.profile
        } else {
            profiles.append(record.profile)
        }
    }

    func deleteProfile(id: String) throws {
        events.append("delete:\(id)")
        profiles.removeAll { $0.id == id }
        records.removeAll { $0.profile.id == id }
    }
}

private final class RecordingTunnelEndpointSessionStore: TunnelEndpointSessionStoring {
    var events: [String] = []
    private let folders: [SessionFolder]
    private let rootSessions: [SessionRecord]
    private let sessionsByFolderID: [String: [SessionRecord]]

    init(
        folders: [SessionFolder] = [],
        rootSessions: [SessionRecord] = [],
        sessionsByFolderID: [String: [SessionRecord]] = [:]
    ) {
        self.folders = folders
        self.rootSessions = rootSessions
        self.sessionsByFolderID = sessionsByFolderID
    }

    func listFolders() throws -> [SessionFolder] {
        events.append("folders")
        return folders
    }

    func listSessions(folderID: String?) throws -> [SessionRecord] {
        events.append("sessions:\(folderID ?? "nil")")
        if let folderID {
            return sessionsByFolderID[folderID] ?? []
        }
        return rootSessions
    }
}

private final class RecordingTunnelProfileEditor: TunnelProfileEditing {
    var events: [String] = []
    var endpointSessionIDs: [[String]] = []
    var endpointSessionTitles: [[String]] = []
    private let createdProfile: TunnelProfile?
    private let editedProfile: TunnelProfile?
    private let endpointSessionID: String?

    init(
        createdProfile: TunnelProfile? = nil,
        editedProfile: TunnelProfile? = nil,
        endpointSessionID: String? = nil
    ) {
        self.createdProfile = createdProfile
        self.editedProfile = editedProfile
        self.endpointSessionID = endpointSessionID
    }

    func makeTunnelProfile(
        existingRecord: TunnelProfileRecord?,
        existingProfiles: [TunnelProfile],
        endpointSessions: [TunnelEndpointSession],
        parentWindow: NSWindow?
    ) -> TunnelProfileEditResult? {
        endpointSessionIDs.append(endpointSessions.map(\.id))
        endpointSessionTitles.append(endpointSessions.map(\.title))
        if let existingRecord {
            events.append("edit:\(existingRecord.profile.id):\(existingProfiles.count)")
            return editedProfile.map { TunnelProfileEditResult(profile: $0, endpointSessionID: endpointSessionID) }
        }
        events.append("create:\(existingProfiles.count)")
        return createdProfile.map { TunnelProfileEditResult(profile: $0, endpointSessionID: endpointSessionID) }
    }
}

private final class RecordingTunnelProfileDeletionConfirmation: TunnelProfileDeletionConfirming {
    var events: [String] = []
    private let shouldDelete: Bool

    init(shouldDelete: Bool) {
        self.shouldDelete = shouldDelete
    }

    func shouldDeleteTunnelProfiles(_ profiles: [TunnelProfile], parentWindow: NSWindow?) -> Bool {
        events.append("delete:\(profiles.map(\.id).joined(separator: ","))")
        return shouldDelete
    }
}

private let matchingTunnelProfileIDToken = "__matching_tunnel_profile_id__"

private final class RecordingTunnelRuntimeBridge: TunnelRuntimeBridging {
    var startedProfiles: [TunnelProfile] = []
    var stoppedProfiles: [TunnelProfile] = []
    var stoppedStates: [TunnelState] = []
    var polledProfileIDs: [String] = []
    var checkedProfiles: [TunnelProfile] = []
    private let startError: Error?
    private let portCheckError: Error?
    private var startErrors: [Error?]
    private var startStatuses: [TunnelRuntimeStatus]
    private var stopErrors: [Error?]
    private var stopStatuses: [TunnelRuntimeStatus]
    private var polledStatuses: [TunnelRuntimeStatus]
    private var pollErrors: [Error?]

    init(
        startError: Error? = nil,
        startErrors: [Error?] = [],
        startStatuses: [TunnelRuntimeStatus] = [],
        stopErrors: [Error?] = [],
        stopStatuses: [TunnelRuntimeStatus] = [],
        polledStatuses: [TunnelRuntimeStatus] = [],
        pollErrors: [Error?] = [],
        portCheckError: Error? = nil
    ) {
        self.startError = startError
        self.portCheckError = portCheckError
        self.startErrors = startErrors
        self.startStatuses = startStatuses
        self.stopErrors = stopErrors
        self.stopStatuses = stopStatuses
        self.polledStatuses = polledStatuses
        self.pollErrors = pollErrors
    }

    func checkLocalPortAvailable(_ profile: TunnelProfile) throws {
        checkedProfiles.append(profile)
        if let portCheckError {
            throw portCheckError
        }
    }

    func start(profile: TunnelProfile) throws -> TunnelRuntimeStatus {
        if let startError {
            throw startError
        }
        startedProfiles.append(profile)
        if !startErrors.isEmpty, let error = startErrors.removeFirst() {
            throw error
        }
        if !startStatuses.isEmpty {
            return resolvedStatus(startStatuses.removeFirst(), profileID: profile.id)
        }
        return TunnelRuntimeStatus(profileId: profile.id, state: .running, message: "running")
    }

    func stop(profile: TunnelProfile, state: TunnelState) throws -> TunnelRuntimeStatus {
        stoppedProfiles.append(profile)
        stoppedStates.append(state)
        if !stopErrors.isEmpty, let error = stopErrors.removeFirst() {
            throw error
        }
        if !stopStatuses.isEmpty {
            return resolvedStatus(stopStatuses.removeFirst(), profileID: profile.id)
        }
        return TunnelRuntimeStatus(profileId: profile.id, state: .stopped, message: "stopped")
    }

    func poll(profileID: String) throws -> TunnelRuntimeStatus {
        polledProfileIDs.append(profileID)
        if !pollErrors.isEmpty, let error = pollErrors.removeFirst() {
            throw error
        }
        if !polledStatuses.isEmpty {
            return resolvedStatus(polledStatuses.removeFirst(), profileID: profileID)
        }
        return TunnelRuntimeStatus(profileId: profileID, state: .running, message: "running")
    }

    private func resolvedStatus(_ status: TunnelRuntimeStatus, profileID: String) -> TunnelRuntimeStatus {
        guard status.profileId == matchingTunnelProfileIDToken else {
            return status
        }
        return TunnelRuntimeStatus(profileId: profileID, state: status.state, message: status.message)
    }
}

@MainActor
private final class RecordingTunnelLocalPortConflictPresenter: TunnelLocalPortConflictPresenting {
    let saveWithoutStarting: Bool
    var savePromptProfileIDs: [String] = []
    var blockedProfileIDs: [String] = []

    init(saveWithoutStarting: Bool) {
        self.saveWithoutStarting = saveWithoutStarting
    }

    func shouldSaveWithoutStarting(_ profile: TunnelProfile, parentWindow: NSWindow?) -> Bool {
        savePromptProfileIDs.append(profile.id)
        return saveWithoutStarting
    }

    func showStartBlocked(_ profile: TunnelProfile, parentWindow: NSWindow?) {
        blockedProfileIDs.append(profile.id)
    }
}

private final class RetryingTunnelRuntimeBridge: TunnelRuntimeBridging {
    var failuresBeforeSuccess: Int
    let conflictAfterRetries: Bool
    let liveSessionContext: TunnelLiveSessionContext?
    var startAttempts = 0
    var changeGatewayDuringAuthentication = false
    var changeGatewayOnFailure = false
    var gateway = "original"
    var resolutions = 0
    var stops = 0

    func desktopGatewayFingerprint(for record: TunnelProfileRecord) throws -> String? { gateway }

    func resolveLiveSessionContext(for record: TunnelProfileRecord) throws -> TunnelLiveSessionContext? {
        resolutions += 1
        if changeGatewayDuringAuthentication { gateway = "changed" }
        return liveSessionContext
    }

    init(
        failuresBeforeSuccess: Int,
        conflictAfterRetries: Bool = false,
        liveSessionContext: TunnelLiveSessionContext? = nil
    ) {
        self.failuresBeforeSuccess = failuresBeforeSuccess
        self.conflictAfterRetries = conflictAfterRetries
        self.liveSessionContext = liveSessionContext
    }

    func captureLiveSessionContext() -> TunnelLiveSessionContext? {
        liveSessionContext
    }

    func start(profile: TunnelProfile) throws -> TunnelRuntimeStatus {
        startAttempts += 1
        guard failuresBeforeSuccess == 0 else {
            if changeGatewayOnFailure { gateway = "changed" }
            failuresBeforeSuccess -= 1
            throw SshRuntimeError.Timeout
        }
        if conflictAfterRetries {
            throw TunnelError.LocalPortInUse
        }
        return TunnelRuntimeStatus(profileId: profile.id, state: .running, message: "running")
    }

    func start(record: TunnelProfileRecord) throws -> TunnelRuntimeStatus {
        try start(profile: record.profile)
    }

    func poll(profileID: String) throws -> TunnelRuntimeStatus {
        TunnelRuntimeStatus(profileId: profileID, state: .running, message: "running")
    }

    func stop(profile: TunnelProfile, state: TunnelState) throws -> TunnelRuntimeStatus {
        stops += 1
        return TunnelRuntimeStatus(profileId: profile.id, state: .stopped, message: "stopped")
    }
}

private final class BlockingStartTunnelRuntimeBridge: TunnelRuntimeBridging {
    let startEntered = XCTestExpectation(description: "Remote browser proxy start entered")
    let startReturned = XCTestExpectation(description: "Remote browser proxy start returned")
    private let liveSessionContext: TunnelLiveSessionContext
    private let startGate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var capturedOnMainThread = false
    private var startedOnMainThread = true
    private var receivedContext: TunnelLiveSessionContext?

    init(liveSessionContext: TunnelLiveSessionContext) {
        self.liveSessionContext = liveSessionContext
    }

    var snapshotWasCapturedOnMainThread: Bool {
        lock.withLock { capturedOnMainThread }
    }

    var startWasCalledOnMainThread: Bool {
        lock.withLock { startedOnMainThread }
    }

    var receivedLiveSessionContext: TunnelLiveSessionContext? {
        lock.withLock { receivedContext }
    }

    func captureLiveSessionContext() -> TunnelLiveSessionContext? {
        lock.withLock {
            capturedOnMainThread = Thread.isMainThread
        }
        return liveSessionContext
    }

    func start(profile: TunnelProfile) throws -> TunnelRuntimeStatus {
        try start(profile: profile, liveSessionContext: nil)
    }

    func start(
        profile: TunnelProfile,
        liveSessionContext: TunnelLiveSessionContext?
    ) throws -> TunnelRuntimeStatus {
        lock.withLock {
            startedOnMainThread = Thread.isMainThread
            receivedContext = liveSessionContext
        }
        startEntered.fulfill()
        startGate.wait()
        startReturned.fulfill()
        return TunnelRuntimeStatus(profileId: profile.id, state: .running, message: "running")
    }

    func poll(profileID: String) throws -> TunnelRuntimeStatus {
        TunnelRuntimeStatus(profileId: profileID, state: .running, message: "running")
    }

    func stop(profile: TunnelProfile, state: TunnelState) throws -> TunnelRuntimeStatus {
        TunnelRuntimeStatus(profileId: profile.id, state: .stopped, message: "stopped")
    }

    func resumeStart() {
        startGate.signal()
    }
}

private struct NoOpRemoteFilesBridge: RemoteFilesBridging {
    func parseRemoteListing(_ input: String) throws -> [RemoteFileEntry] {
        []
    }

    func listLiveRemoteDirectory(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        expectedFingerprintSHA256: String,
        remotePath: String
    ) throws -> [RemoteFileEntry] {
        []
    }

    func createLiveRemoteDirectory(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        expectedFingerprintSHA256: String,
        remotePath: String
    ) throws {}

    func renameLiveRemotePath(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        expectedFingerprintSHA256: String,
        fromPath: String,
        toPath: String
    ) throws {}

    func deleteLiveRemotePath(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        expectedFingerprintSHA256: String,
        remotePath: String,
        recursive: Bool
    ) throws {}

    func chmodLiveRemotePath(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        expectedFingerprintSHA256: String,
        remotePath: String,
        mode: String
    ) throws {}
}

private struct TunnelRuntimeBridgeError: Error {
    let message: String
}

private final class RecordingLiveTunnelCoreBridge: LiveTunnelCoreBridging {
    var startedConfigs: [SshConnectionConfig] = []
    var startedProfiles: [TunnelProfile] = []
    var startedProxyJumps: [SshProxyJumpRuntimeConfig] = []
    var expectedFingerprints: [String] = []

    func checkLocalPortAvailable(_ profile: TunnelProfile) throws {}

    func startLiveLocalTunnelRuntime(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        expectedFingerprintSHA256: String,
        profile: TunnelProfile
    ) throws -> TunnelRuntimeStatus {
        startedConfigs.append(config)
        startedProfiles.append(profile)
        expectedFingerprints.append(expectedFingerprintSHA256)
        return TunnelRuntimeStatus(profileId: profile.id, state: .running, message: "running")
    }

    func startLiveLocalTunnelRuntimeWithProxyJump(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        proxyJump: SshProxyJumpRuntimeConfig,
        profile: TunnelProfile
    ) throws -> TunnelRuntimeStatus {
        startedConfigs.append(config)
        startedProfiles.append(profile)
        startedProxyJumps.append(proxyJump)
        return TunnelRuntimeStatus(profileId: profile.id, state: .running, message: "running")
    }

    func closeLiveTunnelRuntime(profileID: String) throws -> TunnelRuntimeStatus {
        TunnelRuntimeStatus(profileId: profileID, state: .stopped, message: "stopped")
    }

    func pollLiveTunnelRuntime(profileID: String) throws -> TunnelRuntimeStatus {
        TunnelRuntimeStatus(profileId: profileID, state: .running, message: "running")
    }

    func stopTunnelRuntime(state: TunnelState) throws -> TunnelState {
        .stopped
    }
}

private final class RecordingTunnelEndpointSessionResolver: TunnelEndpointSessionResolving {
    var resolvedSessionIDs: [String] = []
    private let sessions: [SessionRecord]

    private let configLoader: (String, String) throws -> String?

    init(sessions: [SessionRecord], configLoader: @escaping (String, String) throws -> String? = { _, _ in nil }) {
        self.configLoader = configLoader
        self.sessions = sessions
    }

    func configJSON(id: String, databasePath: String) throws -> String? {
        try configLoader(id, databasePath)
    }

    func resolveEndpointSession(id: String) throws -> SessionRecord {
        resolvedSessionIDs.append(id)
        guard let session = sessions.first(where: { $0.id == id }) else {
            throw TunnelEndpointSessionResolutionError.missingSession
        }
        return session
    }
}

private final class RecordingEndpointTunnelContextBuilder: TunnelLiveSessionContextBuilding {
    var configs: [SshConnectionConfig] = []
    var databasePaths: [String] = []
    private let context: TunnelLiveSessionContext

    init(
        context: TunnelLiveSessionContext = TunnelLiveSessionContext(
            config: sshConfig(),
            secret: .agent,
            expectedFingerprintSHA256: "SHA256:test"
        )
    ) {
        self.context = context
    }

    var selections: [SSHProxyJumpSelection] = []
    var resolvedJumpHosts: [String] = []

    func makeTunnelLiveSessionContext(config: SshConnectionConfig, databasePath: String,
                                      proxyJumpSelection: SSHProxyJumpSelection,
                                      proxyJumpSessionResolver: (String) throws -> SessionRecord?) throws -> TunnelLiveSessionContext {
        selections.append(proxyJumpSelection)
        if case .session(let id) = proxyJumpSelection, let session = try proxyJumpSessionResolver(id) {
            resolvedJumpHosts.append(session.host)
        }
        return try makeTunnelLiveSessionContext(config: config, databasePath: databasePath)
    }

    func makeTunnelLiveSessionContext(
        config: SshConnectionConfig,
        databasePath: String
    ) throws -> TunnelLiveSessionContext {
        configs.append(config)
        databasePaths.append(databasePath)
        return context
    }
}

private func sshConfig() -> SshConnectionConfig {
    SshConnectionConfig(
        host: "example.com",
        port: 22,
        username: "deploy",
        authMethod: .agent,
        connectTimeoutMs: 10_000
    )
}

private func savedSession(
    id: String,
    name: String,
    protocol sessionProtocol: String,
    host: String,
    port: UInt32,
    credentialID: String? = nil
) -> SessionRecord {
    SessionRecord(
        id: id,
        folderId: nil,
        name: name,
        protocol: sessionProtocol,
        host: host,
        port: port,
        username: "ops",
        privateKeyPath: "/Users/me/.ssh/id_ed25519",
        credentialId: credentialID,
        tags: [],
        lastOpenedAt: nil
    )
}

private extension NSTableView {
    func viewText(atColumn column: Int, row: Int) -> String? {
        let cell = view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView
        return cell?.textField?.stringValue
    }
}

private extension NSView {
    func firstSubview(withIdentifier identifier: String) -> NSView? {
        if accessibilityIdentifier() == identifier {
            return self
        }

        for subview in subviews {
            if let match = subview.firstSubview(withIdentifier: identifier) {
                return match
            }
        }

        return nil
    }

    func firstSubview<T: NSView>(ofType type: T.Type) -> T? {
        if let view = self as? T {
            return view
        }

        for subview in subviews {
            if let match = subview.firstSubview(ofType: type) {
                return match
            }
        }

        return nil
    }
}

private extension InspectorViewController {
    var tunnelsViewControllerForTesting: TunnelsViewController {
        tunnelsViewController!
    }
}

@MainActor
private func waitForTunnelAsync(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    XCTAssertTrue(condition(), file: file, line: line)
}

@MainActor
private func waitForTunnelTestCondition(
    timeout: TimeInterval = 1,
    condition: () -> Bool
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return true
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

private extension TunnelsViewController {
    func startForTesting(profile: TunnelProfile) throws -> TunnelRuntimeStatus {
        let mirror = Mirror(reflecting: self)
        guard let bridge = mirror.children.first(where: { $0.label == "runtimeBridge" })?.value as? TunnelRuntimeBridging else {
            XCTFail("missing runtimeBridge")
            return TunnelRuntimeStatus(profileId: profile.id, state: .failed, message: "missing_bridge")
        }
        return try bridge.start(profile: profile)
    }

    func pollTunnelsForTesting() {
        pollActiveTunnels()
    }
}

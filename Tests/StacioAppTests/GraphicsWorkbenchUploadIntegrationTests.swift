import StacioCoreBindings
import XCTest
@testable import StacioApp

@MainActor
final class GraphicsWorkbenchUploadIntegrationTests: XCTestCase {
    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: @escaping () -> Bool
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

    func testOpeningSavedVNCInjectsUploadHandlerAndReportsMissingSSH() throws {
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let controller = WorkbenchWindowController(
            workspaceViewController: workspace,
            databasePathProvider: { databaseURL.path },
            graphicsRuntimeManager: UploadIntegrationGraphicsRuntimeManager(),
            graphicsAdapterPathProvider: { _ in
                "/Applications/Stacio.app/Contents/Adapters/vnc"
            }
        )
        let session = try Self.savedDesktop("vnc", databaseURL)

        controller.loadWindow()
        _ = try controller.openSavedSession(session)
        let pane = try XCTUnwrap(
            workspace.currentTerminalPane as? GraphicsSessionPaneViewController
        )

        let handler = try XCTUnwrap(pane.fileUploadHandler)
        var uploadError: String?
        handler(["/tmp/report.txt"]) { result in
            if case let .failure(error) = result {
                uploadError = error.localizedDescription
            }
        }

        XCTAssertEqual(
            uploadError,
            "请先建立同一主机的 SSH 连接以使用文件传输功能"
        )
    }

    func testCancelingRDPFormRemovesPendingGraphicsPane() throws {
        var formPresentationCount = 0
        let recentRecorder = UploadIntegrationSavedSessionOpenRecorder()
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stacio-rdp-cancel-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let controller = WorkbenchWindowController(
            workspaceViewController: workspace,
            savedSessionOpenRecorder: recentRecorder,
            databasePathProvider: { databaseURL.path },
            graphicsRuntimeManager: UploadIntegrationGraphicsRuntimeManager(),
            rdpSessionFormPresenter: { _, _, completion in
                formPresentationCount += 1
                completion(nil)
            },
            graphicsAdapterPathProvider: { _ in "" }
        )

        controller.loadWindow()
        _ = try controller.openSavedSession(Self.savedDesktop("rdp", databaseURL))
        let pendingPane = try XCTUnwrap(
            workspace.currentTerminalPane as? GraphicsSessionPaneViewController
        )

        XCTAssertTrue(waitUntil {
            formPresentationCount == 1 && workspace.openTerminalPaneCount == 0
        })
        XCTAssertFalse(workspace.currentTerminalPane === pendingPane)
        XCTAssertTrue(recentRecorder.requests.isEmpty)
    }

    func testClosingDesktopBeforeStartIgnoresQueuedLaunchAndLateFormResult() throws {
        let db = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: db) }
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let runtime = SequencedUploadIntegrationGraphicsRuntimeManager(outcomes: [
            .failure(GraphicsUploadIntegrationTestError.startFailed), .failure(GraphicsUploadIntegrationTestError.startFailed)
        ])
        let recorder = UploadIntegrationSavedSessionOpenRecorder()
        var submit: ((RDPSessionFormResult?) -> Void)?
        let controller = WorkbenchWindowController(workspaceViewController: workspace, savedSessionOpenRecorder: recorder,
            databasePathProvider: { db.path }, graphicsRuntimeManager: runtime,
            rdpSessionFormPresenter: { _, _, done in submit = done },
            graphicsAdapterPathProvider: { _ in "/Applications/Stacio.app/Contents/Adapters/vnc" })
        controller.loadWindow()
        _ = try controller.openSavedSession(Self.savedDesktop("rdp", db))
        let rdp = try XCTUnwrap(workspace.currentTerminalPane as? GraphicsSessionPaneViewController)
        XCTAssertTrue(waitUntil { submit != nil })
        workspace.closeCurrentTerminal()
        submit?(RDPSessionFormResult(user: "fixture", password: "fixture", domain: nil,
            security: .nla, ignoreCert: false, width: 800, height: 600, quality: 7))
        XCTAssertTrue(recorder.requests.isEmpty)
        _ = try controller.openSavedSession(Self.savedDesktop("vnc", db))
        let vnc = try XCTUnwrap(workspace.currentTerminalPane as? GraphicsSessionPaneViewController)
        workspace.closeCurrentTerminal()
        withExtendedLifetime((rdp, vnc)) {
            XCTAssertFalse(waitUntil(timeout: 0.3) { !runtime.requests.isEmpty })
        }
        XCTAssertEqual(workspace.openTerminalPaneCount, 0)
    }

    func testCompleteSavedRDPStartsDirectlyWithSavedSettings() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stacio-rdp-prefill-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = KeychainCredentialStore(backend: InMemoryKeychainBackend())
        let saver = KeychainSessionSidebarCredentialSaver(databasePath: databaseURL.path, keychainStore: store)
        let credential = try saver.saveCredential(kind: "password", label: "RDP test", account: "Administrator@windows.example.com", secret: "fixture-secret")
        let session = try CoreBridge.createSessionRecord(
            databasePath: databaseURL.path,
            draft: SessionDraft(
                folderId: nil,
                name: "RDP Desktop",
                protocol: "rdp",
                host: "windows.example.com",
                port: 3389,
                username: "Administrator",
                privateKeyPath: nil,
                credentialId: credential.id,
                tags: [],
                configJson: #"{"rdpDomain":"CORP","rdpSecurity":"tls","rdpIgnoreCert":true,"rdpWidth":1440,"rdpHeight":900,"rdpQuality":8,"drive":"share:/tmp","usbDevices":["ignored"]}"#
            )
        )
        let runtimeManager = SequencedUploadIntegrationGraphicsRuntimeManager(
            outcomes: [
                .success(
                    GraphicsRuntimeStatus(
                        runtimeID: "graphics_rdp_prefill",
                        status: "running",
                        diagnostic: "connected",
                        presentation: .embeddedSurface
                    )
                )
            ]
        )
        let recentRecorder = UploadIntegrationSavedSessionOpenRecorder()
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let controller = WorkbenchWindowController(
            workspaceViewController: workspace,
            savedSessionOpenRecorder: recentRecorder,
            graphicsCredentialStore: store,
            databasePathProvider: { databaseURL.path },
            graphicsRuntimeManager: runtimeManager,
            rdpSessionFormPresenter: { _, _, _ in XCTFail("Saved credentials must bypass the form") },
            graphicsAdapterPathProvider: { _ in "" }
        )

        controller.loadWindow()
        _ = try controller.openSavedSession(session)

        XCTAssertTrue(waitUntil { runtimeManager.requests.count == 1 })
        let request = try XCTUnwrap(runtimeManager.requests.first)
        let arguments = request.arguments
        XCTAssertNil(controller.window?.attachedSheet)
        XCTAssertEqual(uploadIntegrationArgumentValue("--user", in: arguments), "Administrator")
        XCTAssertEqual(uploadIntegrationArgumentValue("--password", in: arguments), "fixture-secret")
        XCTAssertEqual(uploadIntegrationArgumentValue("--width", in: arguments), "1440")
        XCTAssertEqual(uploadIntegrationArgumentValue("--height", in: arguments), "900")
        XCTAssertEqual(uploadIntegrationArgumentValue("--quality", in: arguments), "8")
        XCTAssertNil(uploadIntegrationArgumentValue("--drive", in: arguments))
        XCTAssertTrue(request.rdpUSBDevices.isEmpty)
        XCTAssertFalse(request.parsedArguments.redacted.contains("fixture-secret"))
        XCTAssertEqual(uploadIntegrationArgumentValue("--domain", in: arguments), "CORP")
        XCTAssertEqual(uploadIntegrationArgumentValue("--security", in: arguments), "tls")
        XCTAssertTrue(arguments.contains("--ignore-cert"))
        XCTAssertEqual(recentRecorder.requests.map(\.id), [session.id])
    }

    func testRDPRequestsMissingLoginOnceAndKeepsSavedCredentialsForExplicitOptions() throws {
        let db = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: db) }
        let store = KeychainCredentialStore(backend: InMemoryKeychainBackend())
        let saver = KeychainSessionSidebarCredentialSaver(databasePath: db.path, keychainStore: store)
        let credential = try saver.saveCredential(kind: "password", label: "test", account: "admin@desktop.example.com", secret: "  fixture  ")
        func makeRecord(user: String?, credentialID: String?) throws -> SessionRecord {
            try CoreBridge.createSessionRecord(databasePath: db.path, draft: SessionDraft(
                folderId: nil, name: UUID().uuidString, protocol: "rdp", host: "desktop.example.com", port: 3389,
                username: user, privateKeyPath: nil, credentialId: credentialID, tags: [],
                configJson: #"{"rdpDomain":"CORP","rdpQuality":8}"#))
        }
        let saved = try makeRecord(user: "admin", credentialID: credential.id)
        let missing = try makeRecord(user: nil, credentialID: nil)
        let stale = try saver.saveCredential(kind: "password", label: "stale", account: "test@desktop.example.com", secret: "fixture")
        let unavailable = try makeRecord(user: "test", credentialID: stale.id)
        try store.delete(id: stale.id, account: stale.keychainAccount)
        let vnc = try Self.savedDesktop("vnc", db)
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let recorder = UploadIntegrationSavedSessionOpenRecorder()
        var forms: [RDPSessionFormPrefill] = []
        let controller = WorkbenchWindowController(workspaceViewController: workspace,
            savedSessionOpenRecorder: recorder, savedSessionAuthenticationPromptPresenter: UnexpectedDesktopPrompt(),
            graphicsCredentialStore: store, databasePathProvider: { db.path },
            rdpSessionFormPresenter: { _, prefill, completion in
                forms.append(prefill)
                completion(nil)
            })
        controller.loadWindow()
        let sidebar = try XCTUnwrap(controller.contentSplitViewController.splitViewItems.first?.viewController as? SessionSidebarViewController)
        sidebar.reloadSessions()
        XCTAssertTrue(sidebar.contextMenuTitlesForTesting(id: saved.id).contains("连接选项…"))
        XCTAssertFalse(sidebar.contextMenuTitlesForTesting(id: vnc.id).contains("连接选项…"))
        sidebar.performContextMenuActionForTesting(.rdpOptions, id: saved.id)
        XCTAssertTrue(waitUntil { forms.count == 1 && workspace.openTerminalPaneCount == 0 })
        let manual = try XCTUnwrap(forms.first)
        XCTAssertTrue(manual.showsOptions)
        XCTAssertEqual(manual.password, "  fixture  ")
        XCTAssertFalse(String(reflecting: manual).contains("fixture"))
        XCTAssertEqual(manual.display.quality, 8)
        for record in [missing, unavailable] {
            let expectedCount = forms.count + 1
            _ = try controller.openSavedSession(record)
            XCTAssertTrue(waitUntil { forms.count == expectedCount && workspace.openTerminalPaneCount == 0 })
            XCTAssertEqual(forms.last?.user, record.username ?? "")
            XCTAssertEqual(forms.last?.password, "")
            XCTAssertEqual(forms.last?.showsOptions, false)
            XCTAssertEqual(forms.last?.domain, "CORP")
        }
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    func testVNCFailureRetryReusesRequestStopsOldRuntimeAndAttachesReplacement() throws {
        let replacementSession = UploadIntegrationEmbeddedGraphicsSession()
        let replacementAttachment = GraphicsRuntimeAttachment(
            runtimeID: "graphics_vnc_retry_replacement",
            kind: .embeddedGraphics,
            session: replacementSession
        )
        let runtimeManager = SequencedUploadIntegrationGraphicsRuntimeManager(
            outcomes: [
                .failure(GraphicsUploadIntegrationTestError.startFailed),
                .success(
                    GraphicsRuntimeStatus(
                        runtimeID: "graphics_vnc_retry_replacement",
                        status: "running",
                        diagnostic: "connected",
                        attachment: replacementAttachment,
                        presentation: .embeddedSurface
                    )
                )
            ],
            gatedAttempt: 2
        )
        defer { runtimeManager.releaseStartGate() }
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let controller = WorkbenchWindowController(
            workspaceViewController: workspace,
            databasePathProvider: { databaseURL.path },
            graphicsRuntimeManager: runtimeManager,
            graphicsAdapterPathProvider: { _ in
                "/Applications/Stacio.app/Contents/Adapters/vnc"
            }
        )

        controller.loadWindow()
        _ = try controller.openSavedSession(Self.savedDesktop("vnc", databaseURL))
        let pane = try XCTUnwrap(
            workspace.currentTerminalPane as? GraphicsSessionPaneViewController
        )

        XCTAssertTrue(waitUntil {
            runtimeManager.requests.count == 1
                && pane.visibleTextSnapshotForTesting.contains(
                    L10n.TerminalLifecycle.connectionFailed
                )
        })
        let retryButton = try XCTUnwrap(
            uploadIntegrationSubview(
                in: pane.view,
                identifier: "Stacio.ConnectionState.retry"
            ) as? NSButton
        )
        XCTAssertFalse(retryButton.isHidden)

        retryButton.performClick(nil as Any?)

        XCTAssertTrue(waitUntil { runtimeManager.requests.count == 2 })
        XCTAssertEqual(
            pane.visibleTextSnapshotForTesting,
            "\(L10n.TerminalLifecycle.connecting)\nVNC · desktop.example.com:5900"
        )
        XCTAssertTrue(runtimeManager.stoppedRuntimeIDs.isEmpty)
        XCTAssertEqual(runtimeManager.requests[0], runtimeManager.requests[1])

        runtimeManager.releaseStartGate()

        XCTAssertTrue(waitUntil {
            pane.runtimeID == "graphics_vnc_retry_replacement"
                && pane.hasEmbeddedRenderSurfaceForTesting
        })

        pane.closeGraphicsRuntime()
        pane.closeGraphicsRuntime()

        XCTAssertEqual(
            runtimeManager.stoppedRuntimeIDs,
            ["graphics_vnc_retry_replacement"]
        )
    }

    func testRDPFailureRetryReusesInMemoryCredentialsWithoutPresentingFormAgain() throws {
        let runtimeManager = SequencedUploadIntegrationGraphicsRuntimeManager(
            outcomes: [
                .failure(GraphicsUploadIntegrationTestError.startFailed),
                .success(
                    GraphicsRuntimeStatus(
                        runtimeID: "graphics_rdp_retry_replacement",
                        status: "running",
                        diagnostic: "connected",
                        presentation: .embeddedSurface
                    )
                )
            ]
        )
        var formPresentationCount = 0
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let controller = WorkbenchWindowController(
            workspaceViewController: workspace,
            databasePathProvider: { databaseURL.path },
            graphicsRuntimeManager: runtimeManager,
            rdpSessionFormPresenter: { _, prefill, completion in
                formPresentationCount += 1
                XCTAssertEqual(prefill.user, "admin")
                completion(
                    RDPSessionFormResult(
                        user: "admin",
                        password: "rdp-secret",
                        domain: "CORP",
                        security: .nla,
                        ignoreCert: true,
                        width: 1440,
                        height: 900,
                        quality: 8
                    )
                )
            },
            graphicsAdapterPathProvider: { _ in "" }
        )

        controller.loadWindow()
        _ = try controller.openSavedSession(Self.savedDesktop("rdp", databaseURL))
        let pane = try XCTUnwrap(
            workspace.currentTerminalPane as? GraphicsSessionPaneViewController
        )

        XCTAssertTrue(waitUntil {
            formPresentationCount == 1
                && runtimeManager.requests.count == 1
                && pane.visibleTextSnapshotForTesting.contains(
                    L10n.TerminalLifecycle.connectionFailed
                )
        })
        let retryButton = try XCTUnwrap(
            uploadIntegrationSubview(
                in: pane.view,
                identifier: "Stacio.ConnectionState.retry"
            ) as? NSButton
        )

        retryButton.performClick(nil as Any?)

        XCTAssertTrue(waitUntil {
            runtimeManager.requests.count == 2
                && pane.runtimeID == "graphics_rdp_retry_replacement"
        })
        XCTAssertEqual(formPresentationCount, 1)
        XCTAssertEqual(runtimeManager.requests[0], runtimeManager.requests[1])
        XCTAssertTrue(runtimeManager.requests[1].arguments.contains("rdp-secret"))
        XCTAssertFalse(pane.diagnostic.launchArguments.contains("rdp-secret"))
        XCTAssertTrue(pane.diagnostic.launchArguments.contains("<redacted>"))
        XCTAssertFalse(pane.visibleTextSnapshotForTesting.contains("rdp-secret"))
        XCTAssertTrue(runtimeManager.stoppedRuntimeIDs.isEmpty)
    }

    func testDeletedGatewayBlocksBothDesktopClientsAndRetryReadsCurrentRoute() throws {
        for kind in ["rdp", "vnc"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let record = try Self.savedDesktop(kind, url, config: #"{"desktopGatewayID":"missing"}"#)
            let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
            let manager = SequencedUploadIntegrationGraphicsRuntimeManager(outcomes: [
                .success(GraphicsRuntimeStatus(runtimeID: "updated_desktop_\(kind)", status: "running", diagnostic: "running"))
            ])
            let controller = WorkbenchWindowController(
                workspaceViewController: workspace, licenseAccess: UnrestrictedLicenseFeatureAccessProvider(),
                databasePathProvider: { url.path }, graphicsRuntimeManager: manager,
                rdpSessionFormPresenter: { _, _, reply in reply(RDPSessionFormResult(
                    user: "test", password: "example", domain: nil, security: .nla, ignoreCert: false,
                    width: 800, height: 600, quality: 7)) },
                graphicsAdapterPathProvider: { _ in "/Applications/Stacio.app/Contents/Adapters/vnc" }
            )
            controller.loadWindow()
            _ = try controller.openSavedSession(record)
            let pane = try XCTUnwrap(workspace.currentTerminalPane as? GraphicsSessionPaneViewController)
            XCTAssertTrue(waitUntil { pane.visibleTextSnapshotForTesting.contains("找不到此桌面会话指定的 SSH 网关") })
            XCTAssertTrue(manager.requests.isEmpty)
            let retry = try XCTUnwrap(uploadIntegrationSubview(in: pane.view, identifier: "Stacio.ConnectionState.retry") as? NSButton)
            _ = try CoreBridge.updateSessionRecord(databasePath: url.path, id: record.id, update: SessionUpdate(
                name: nil, protocol: nil, folderId: nil, host: nil, port: nil, username: nil, privateKeyPath: nil,
                credentialId: nil, tags: nil, configJson: "{}"))
            retry.performClick(nil)
            XCTAssertTrue(waitUntil { manager.requests.count == 1 && pane.runtimeID == "updated_desktop_\(kind)" })
            XCTAssertNil(manager.requests.first?.desktopForwardID, "Retry should use newly selected direct connection")
            workspace.closeCurrentTerminal()
        }
    }

    func testLateSuccessfulRuntimeIsStoppedWhenPendingGraphicsPaneWasClosed() throws {
        let lateSession = UploadIntegrationEmbeddedGraphicsSession()
        let lateAttachment = GraphicsRuntimeAttachment(
            runtimeID: "graphics_late_after_close",
            kind: .embeddedGraphics,
            session: lateSession
        )
        let runtimeManager = SequencedUploadIntegrationGraphicsRuntimeManager(
            outcomes: [
                .success(
                    GraphicsRuntimeStatus(
                        runtimeID: "graphics_late_after_close",
                        status: "running",
                        diagnostic: "connected",
                        attachment: lateAttachment,
                        presentation: .embeddedSurface
                    )
                )
            ],
            gatedAttempt: 1
        )
        defer { runtimeManager.releaseStartGate() }
        let workspace = WorkspaceViewController(autoStartTerminalProcesses: false)
        let databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let controller = WorkbenchWindowController(
            workspaceViewController: workspace,
            databasePathProvider: { databaseURL.path },
            graphicsRuntimeManager: runtimeManager,
            graphicsAdapterPathProvider: { _ in
                "/Applications/Stacio.app/Contents/Adapters/vnc"
            }
        )

        controller.loadWindow()
        _ = try controller.openSavedSession(Self.savedDesktop("vnc", databaseURL))
        let pane = try XCTUnwrap(
            workspace.currentTerminalPane as? GraphicsSessionPaneViewController
        )
        XCTAssertTrue(waitUntil { runtimeManager.requests.count == 1 })

        pane.closeGraphicsRuntime()
        runtimeManager.releaseStartGate()

        XCTAssertTrue(waitUntil {
            runtimeManager.stoppedRuntimeIDs == ["graphics_late_after_close"]
        })
        XCTAssertNotEqual(pane.runtimeID, "graphics_late_after_close")
    }

    func testLateUploadCompletionDoesNotUpdateReplacementGraphicsSurface() throws {
        let diagnostic = GraphicsSessionDiagnostic(
            protocolName: "VNC",
            host: "desktop.example.com",
            port: 5900,
            adapterPath: "/Applications/Stacio.app/Contents/Adapters/vnc",
            launchArguments: ["desktop.example.com:5900"],
            status: "connected",
            presentation: .embeddedSurface
        )
        let firstSession = UploadIntegrationEmbeddedGraphicsSession()
        let pane = GraphicsSessionPaneViewController(
            runtimeID: "graphics_upload_first",
            title: "VNC Desktop",
            diagnostic: diagnostic,
            attachment: GraphicsRuntimeAttachment(
                runtimeID: "graphics_upload_first",
                kind: .embeddedGraphics,
                session: firstSession
            )
        )
        var pendingCompletion: ((Result<[String], Error>) -> Void)?
        pane.fileUploadHandler = { _, completion in
            pendingCompletion = completion
        }
        _ = pane.view

        pane.simulateRegisteredFileDropForTesting(paths: ["/tmp/report.txt"], at: .zero)
        XCTAssertTrue(pane.isStatusToastVisibleForTesting)
        XCTAssertTrue(pane.statusToastTextForTesting?.contains("正在上传") == true)

        let replacementSession = UploadIntegrationEmbeddedGraphicsSession()
        XCTAssertTrue(
            pane.attachRuntime(
                runtimeID: "graphics_upload_replacement",
                diagnostic: diagnostic,
                attachment: GraphicsRuntimeAttachment(
                    runtimeID: "graphics_upload_replacement",
                    kind: .embeddedGraphics,
                    session: replacementSession
                ),
                onClose: nil
            )
        )
        pendingCompletion?(.success(["/tmp/report.txt"]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(pane.isStatusToastVisibleForTesting)
        XCTAssertNil(pane.statusToastTextForTesting)
    }

    private static func savedDesktop(_ kind: String, _ url: URL, config: String? = nil) throws -> SessionRecord {
        try CoreBridge.createSessionRecord(databasePath: url.path, draft: SessionDraft(
            folderId: nil, name: "Desktop", protocol: kind, host: "desktop.example.com",
            port: kind == "rdp" ? 3389 : 5900, username: "admin", privateKeyPath: nil,
            credentialId: nil, tags: [], configJson: config
        ))
    }

}

private struct UnexpectedDesktopPrompt: SavedSessionAuthenticationPrompting {
    func promptForSavedSessionAuthentication(host: String, initialUsername: String?, parentWindow: NSWindow?) -> SavedSessionAuthenticationInput? {
        XCTFail("The generic credential dialog must not appear before the RDP sheet")
        return nil
    }
}

private final class UploadIntegrationGraphicsRuntimeManager: GraphicsRuntimeManaging {
    func start(request: GraphicsRuntimeStartRequest) throws -> GraphicsRuntimeStatus {
        GraphicsRuntimeStatus(
            runtimeID: "graphics_vnc_upload_integration",
            status: "running",
            diagnostic: "connected"
        )
    }

    func stop(runtimeID: String) -> GraphicsRuntimeStatus {
        GraphicsRuntimeStatus(
            runtimeID: runtimeID,
            status: "stopped",
            diagnostic: "stopped"
        )
    }
}

private enum GraphicsUploadIntegrationTestError: Error {
    case startFailed
}

private final class SequencedUploadIntegrationGraphicsRuntimeManager: GraphicsRuntimeManaging {
    private let lock = NSLock()
    private var outcomes: [Result<GraphicsRuntimeStatus, Error>]
    private let gatedAttempt: Int?
    private let startGate = DispatchSemaphore(value: 0)
    private var recordedRequests: [GraphicsRuntimeStartRequest] = []
    private var recordedStoppedRuntimeIDs: [String] = []

    init(
        outcomes: [Result<GraphicsRuntimeStatus, Error>],
        gatedAttempt: Int? = nil
    ) {
        self.outcomes = outcomes
        self.gatedAttempt = gatedAttempt
    }

    var requests: [GraphicsRuntimeStartRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    var stoppedRuntimeIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedStoppedRuntimeIDs
    }

    func start(request: GraphicsRuntimeStartRequest) throws -> GraphicsRuntimeStatus {
        let attempt: Int
        let outcome: Result<GraphicsRuntimeStatus, Error>
        lock.lock()
        recordedRequests.append(request)
        attempt = recordedRequests.count
        outcome = outcomes.removeFirst()
        lock.unlock()

        if attempt == gatedAttempt {
            startGate.wait()
        }
        return try outcome.get()
    }

    func stop(runtimeID: String) -> GraphicsRuntimeStatus {
        lock.lock()
        recordedStoppedRuntimeIDs.append(runtimeID)
        lock.unlock()
        return GraphicsRuntimeStatus(
            runtimeID: runtimeID,
            status: "stopped",
            diagnostic: "stopped"
        )
    }

    func releaseStartGate() {
        startGate.signal()
    }
}

private final class UploadIntegrationEmbeddedGraphicsSession: EmbeddedGraphicsSession {
    var onFrame: ((GraphicsFrame) -> Void)?
    var onPointerPosition: ((_ x: Int, _ y: Int) -> Void)?
    var onPointerVisibilityChanged: ((_ isVisible: Bool) -> Void)?
    var onPointerBitmap: ((GraphicsPointerBitmap) -> Void)?

    func start() throws {}
    func stop() {}
    func sendInput(_ event: GraphicsInputEvent) {}
}

private final class UploadIntegrationSavedSessionOpenRecorder: SavedSessionOpenRecording {
    private(set) var requests: [(databasePath: String, id: String)] = []

    func markSessionRecordOpened(databasePath: String, id: String) throws -> SessionRecord {
        requests.append((databasePath: databasePath, id: id))
        return SessionRecord(
            id: id,
            folderId: nil,
            name: "RDP Desktop",
            protocol: "rdp",
            host: "windows.example.com",
            port: 3389,
            username: "Administrator",
            privateKeyPath: nil,
            credentialId: nil,
            tags: [],
            lastOpenedAt: "2026-08-04T00:00:00Z"
        )
    }
}

private func uploadIntegrationArgumentValue(_ flag: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else {
        return nil
    }
    return arguments[index + 1]
}

@MainActor
private func uploadIntegrationSubview(in root: NSView, identifier: String) -> NSView? {
    if root.accessibilityIdentifier() == identifier {
        return root
    }
    for subview in root.subviews {
        if let match = uploadIntegrationSubview(in: subview, identifier: identifier) {
            return match
        }
    }
    return nil
}

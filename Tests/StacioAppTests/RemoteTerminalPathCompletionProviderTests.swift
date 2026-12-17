import AppKit
import StacioCoreBindings
import XCTest
@testable import StacioApp

@MainActor
final class RemoteTerminalPathCompletionProviderTests: XCTestCase {
    func testExpiredCacheHidesOldCandidatesUntilRemoteRefreshCompletes() async throws {
        let bridge = MutableRemoteTerminalPathCompletionBridge(entries: [entry("/srv/app-old")])
        let clock = TestUptimeClock()
        let provider = makeProvider(bridge: bridge, clock: clock, cacheLifetime: 2)
        let request = TerminalPathCompletionRequest(parentPath: "/srv", namePrefix: "app-")

        let initialRefresh = expectation(description: "initial remote listing loaded")
        provider.onCandidatesUpdated = { initialRefresh.fulfill() }
        XCTAssertTrue(try provider.candidates(for: request).isEmpty)
        await fulfillment(of: [initialRefresh], timeout: 2)
        XCTAssertEqual(try provider.candidates(for: request).map(\.name), ["app-old"])

        bridge.replaceEntries([entry("/srv/app-new")])
        clock.advance(by: 3)

        let refreshedListing = expectation(description: "expired remote listing refreshed")
        provider.onCandidatesUpdated = { refreshedListing.fulfill() }
        XCTAssertTrue(try provider.candidates(for: request).isEmpty)
        await fulfillment(of: [refreshedListing], timeout: 2)

        XCTAssertEqual(bridge.requestCount, 2)
        XCTAssertEqual(try provider.candidates(for: request).map(\.name), ["app-new"])
    }

    func testSubmittingSSHCommandInvalidatesCachedRemotePaths() async throws {
        let bridge = MutableRemoteTerminalPathCompletionBridge(entries: [entry("/srv/app-old")])
        let clock = TestUptimeClock()
        let context = Self.liveSessionContext
        let provider = makeProvider(
            bridge: bridge,
            clock: clock,
            cacheLifetime: 60,
            context: context
        )
        let request = TerminalPathCompletionRequest(parentPath: "/srv", namePrefix: "app-")

        let initialRefresh = expectation(description: "initial remote listing loaded")
        provider.onCandidatesUpdated = { initialRefresh.fulfill() }
        XCTAssertTrue(try provider.candidates(for: request).isEmpty)
        await fulfillment(of: [initialRefresh], timeout: 2)
        XCTAssertEqual(try provider.candidates(for: request).map(\.name), ["app-old"])

        bridge.replaceEntries([entry("/srv/app-new")])
        let controller = RemoteTerminalPaneViewController(
            runtimeID: "term_remote_path_cache",
            title: "deploy@example.com",
            connectionKind: .ssh,
            liveSessionContext: context,
            eventSink: RecordingPathCacheTerminalEventSink(),
            startsPollingAutomatically: false,
            pathCompletionProvider: provider
        )
        controller.loadView()
        controller.sendInput(Array("rm -r app-old\n".utf8))

        let refreshedListing = expectation(description: "submitted command invalidated cached listing")
        provider.onCandidatesUpdated = { refreshedListing.fulfill() }
        XCTAssertTrue(try provider.candidates(for: request).isEmpty)
        await fulfillment(of: [refreshedListing], timeout: 2)

        XCTAssertEqual(bridge.requestCount, 2)
        XCTAssertEqual(try provider.candidates(for: request).map(\.name), ["app-new"])
    }

    func testReconnectToDifferentHostInvalidatesCachedRemotePaths() async throws {
        let oldContext = Self.liveSessionContext
        let newContext = Self.liveSessionContext(host: "new.example.test")
        let contextBox = TestLiveSessionContextBox()
        contextBox.context = oldContext
        let bridge = MutableRemoteTerminalPathCompletionBridge(entries: [entry("/srv/app-old")])
        let provider = RemoteTerminalPathCompletionProvider(
            bridge: bridge,
            liveSessionContextProvider: { contextBox.context },
            currentDirectoryProvider: { "/srv" },
            cacheLifetime: 60,
            uptimeProvider: { 0 }
        )
        let request = TerminalPathCompletionRequest(parentPath: "/srv", namePrefix: "app-")

        let initialRefresh = expectation(description: "old host listing loaded")
        provider.onCandidatesUpdated = { initialRefresh.fulfill() }
        XCTAssertTrue(try provider.candidates(for: request).isEmpty)
        await fulfillment(of: [initialRefresh], timeout: 2)
        XCTAssertEqual(try provider.candidates(for: request).map(\.name), ["app-old"])

        bridge.replaceEntries([entry("/srv/app-new")])
        let reconnecter = ContextSwitchingPathCacheReconnecter(
            contextBox: contextBox,
            nextContext: newContext
        )
        let controller = RemoteTerminalPaneViewController(
            runtimeID: "term_old_host",
            title: "deploy@example.test",
            liveSessionContext: oldContext,
            eventSink: RecordingPathCacheTerminalEventSink(),
            bridge: NoOpPathCacheRemoteTerminalBridge(),
            reconnecter: reconnecter,
            startsPollingAutomatically: false,
            pathCompletionProvider: provider
        )
        controller.loadView()
        try controller.reconnectTerminal()

        XCTAssertEqual(controller.liveSessionContext?.config.host, "new.example.test")
        let refreshedListing = expectation(description: "new host listing loaded")
        provider.onCandidatesUpdated = { refreshedListing.fulfill() }
        XCTAssertTrue(try provider.candidates(for: request).isEmpty)
        await fulfillment(of: [refreshedListing], timeout: 2)

        XCTAssertEqual(bridge.requestCount, 2)
        XCTAssertEqual(try provider.candidates(for: request).map(\.name), ["app-new"])
    }

    func testTabDoesNotAcceptAnExpiredRemotePathSuggestion() async throws {
        let bridge = MutableRemoteTerminalPathCompletionBridge(entries: [entry("/srv/app-old")])
        let clock = TestUptimeClock()
        let contextBox = TestLiveSessionContextBox()
        let provider = RemoteTerminalPathCompletionProvider(
            bridge: bridge,
            liveSessionContextProvider: { contextBox.context },
            currentDirectoryProvider: { "/srv" },
            cacheLifetime: 2,
            uptimeProvider: { clock.now }
        )
        let observer = TerminalCommandInputObserver()
        let settings = AppSettings()
        let requestText = "cd /srv/app-"

        _ = observer.ingest(
            bytes: Array(requestText.utf8),
            settings: settings,
            pathCompletionProvider: provider
        )
        contextBox.context = Self.liveSessionContext
        let initialRefresh = expectation(description: "initial remote listing loaded")
        provider.onCandidatesUpdated = {
            _ = observer.refreshCompletion(
                settings: settings,
                pathCompletionProvider: provider
            )
            initialRefresh.fulfill()
        }
        _ = observer.refreshCompletion(settings: settings, pathCompletionProvider: provider)
        await fulfillment(of: [initialRefresh], timeout: 2)
        XCTAssertEqual(
            observer.refreshCompletion(settings: settings, pathCompletionProvider: provider)
                .completionSuggestion?.choices.first?.replacement,
            "/srv/app-old/"
        )

        bridge.replaceEntries([entry("/srv/app-new")])
        clock.advance(by: 3)

        let refreshedListing = expectation(description: "expired remote listing refreshed")
        provider.onCandidatesUpdated = {
            _ = observer.refreshCompletion(
                settings: settings,
                pathCompletionProvider: provider
            )
            refreshedListing.fulfill()
        }
        let tab = observer.ingest(
            bytes: [9],
            settings: settings,
            pathCompletionProvider: provider
        )

        XCTAssertNil(tab.acceptedCompletionBytes)
        XCTAssertTrue(tab.shouldConsumeInput)
        XCTAssertEqual(tab.currentLine, requestText)
        await fulfillment(of: [refreshedListing], timeout: 2)
        XCTAssertEqual(
            observer.refreshCompletion(settings: settings, pathCompletionProvider: provider)
                .completionSuggestion?.choices.first?.replacement,
            "/srv/app-new/"
        )
    }

    private func makeProvider(
        bridge: MutableRemoteTerminalPathCompletionBridge,
        clock: TestUptimeClock,
        cacheLifetime: TimeInterval,
        context: TunnelLiveSessionContext? = nil
    ) -> RemoteTerminalPathCompletionProvider {
        let resolvedContext = context ?? Self.liveSessionContext
        return RemoteTerminalPathCompletionProvider(
            bridge: bridge,
            liveSessionContextProvider: { resolvedContext },
            currentDirectoryProvider: { "/srv" },
            cacheLifetime: cacheLifetime,
            uptimeProvider: { clock.now }
        )
    }

    private static let liveSessionContext = TunnelLiveSessionContext(
        config: SshConnectionConfig(
            host: "example.test",
            port: 22,
            username: "tester",
            authMethod: .password(credentialRef: "test-password"),
            connectTimeoutMs: 1_000
        ),
        secret: .password(value: "test-password"),
        expectedFingerprintSHA256: "test-fingerprint"
    )

    private static func liveSessionContext(host: String) -> TunnelLiveSessionContext {
        TunnelLiveSessionContext(
            config: SshConnectionConfig(
                host: host,
                port: 22,
                username: "tester",
                authMethod: .password(credentialRef: "test-password"),
                connectTimeoutMs: 1_000
            ),
            secret: .password(value: "test-password"),
            expectedFingerprintSHA256: "test-fingerprint-\(host)"
        )
    }

    private func entry(_ path: String) -> RemoteFileEntry {
        RemoteFileEntry(
            kind: .directory,
            path: path,
            size: 0,
            modifiedTime: nil,
            linkTarget: nil,
            owner: nil,
            permissions: nil
        )
    }
}

private final class TestUptimeClock {
    private let lock = NSLock()
    private var value: TimeInterval = 0

    var now: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        value += interval
        lock.unlock()
    }
}

private final class TestLiveSessionContextBox {
    private let lock = NSLock()
    private var storedContext: TunnelLiveSessionContext?

    var context: TunnelLiveSessionContext? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedContext
        }
        set {
            lock.lock()
            storedContext = newValue
            lock.unlock()
        }
    }
}

private final class MutableRemoteTerminalPathCompletionBridge: RemoteFilesBridging {
    private let lock = NSLock()
    private var entries: [RemoteFileEntry]
    private var liveDirectoryRequestCount = 0

    init(entries: [RemoteFileEntry]) {
        self.entries = entries
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return liveDirectoryRequestCount
    }

    func replaceEntries(_ entries: [RemoteFileEntry]) {
        lock.lock()
        self.entries = entries
        lock.unlock()
    }

    func parseRemoteListing(_ input: String) throws -> [RemoteFileEntry] { [] }

    func listLiveRemoteDirectory(
        config: SshConnectionConfig,
        secret: SshAuthSecret,
        expectedFingerprintSHA256: String,
        remotePath: String
    ) throws -> [RemoteFileEntry] {
        lock.lock()
        defer { lock.unlock() }
        liveDirectoryRequestCount += 1
        return entries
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

private final class RecordingPathCacheTerminalEventSink: TerminalEventSink {
    func terminalDidResize(runtimeID: String, cols: Int, rows: Int) throws {}
    func terminalDidProduceOutput(runtimeID: String, bytes: [UInt8]) throws {}
    func terminalDidReceiveInput(runtimeID: String, bytes: [UInt8]) throws {}
    func terminalDidClose(runtimeID: String) throws {}
}

@MainActor
private final class ContextSwitchingPathCacheReconnecter: RemoteTerminalReconnecting {
    private let contextBox: TestLiveSessionContextBox
    private let nextContext: TunnelLiveSessionContext

    var liveSessionContext: TunnelLiveSessionContext? { nextContext }

    init(contextBox: TestLiveSessionContextBox, nextContext: TunnelLiveSessionContext) {
        self.contextBox = contextBox
        self.nextContext = nextContext
    }

    func reconnectRemoteTerminal(title: String) throws -> LiveShellStatus {
        contextBox.context = nextContext
        return LiveShellStatus(runtimeId: "term_new_host", status: "running", diagnostic: "running")
    }
}

private final class NoOpPathCacheRemoteTerminalBridge: RemoteTerminalBridging {
    func pollLiveSSHShell(runtimeID: String) throws -> LiveShellStatus {
        LiveShellStatus(runtimeId: runtimeID, status: "running", diagnostic: "running")
    }

    func takeTerminalOutputBatch(runtimeID: String) throws -> TerminalOutputBatch {
        TerminalOutputBatch(runtimeId: runtimeID, bytes: Data(), droppedByteCount: 0)
    }

    func setTerminalOutputPaused(runtimeID: String, paused: Bool) throws -> TerminalRuntime {
        TerminalRuntime(
            id: runtimeID,
            kind: "remote_ssh",
            shellPath: "",
            remoteHost: "example.test",
            remotePort: 22,
            username: "tester",
            cols: 80,
            rows: 24,
            resizeRevision: 0,
            status: "running",
            outputPaused: paused
        )
    }

    func setLiveShellKeepaliveInterval(runtimeID: String, seconds: UInt32) throws {}

    func closeLiveSSHShell(runtimeID: String) throws -> LiveShellStatus {
        LiveShellStatus(runtimeId: runtimeID, status: "closed", diagnostic: "closed")
    }
}
